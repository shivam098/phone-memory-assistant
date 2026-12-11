import AVFoundation
import Foundation
import MemoryCore
import os
import Speech

/// Engine selection diagnostics (no audio or transcript text).
let speechLog = Logger(subsystem: "dev.phonememory.ios", category: "speech")

enum LiveSpeechError: LocalizedError {
    case microphoneDenied
    case speechRecognitionDenied
    case noOnDeviceEngine(String)
    /// Nothing is installed for the language yet, but Apple's on-device model can be downloaded.
    case modelNotDownloaded(CaptureLanguage)
    case engineFailed(String)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Mera Saathi can't use the microphone. Turn it on in Settings › Apps › Mera Saathi."
        case .speechRecognitionDenied:
            return "Speech recognition is off for Mera Saathi. Turn it on in Settings › Apps › Mera Saathi."
        case .noOnDeviceEngine(let detail):
            return detail
        case .modelNotDownloaded(let language):
            return "The on-device speech model for \(language.label) isn't on this iPhone yet. Download it once (it comes from Apple and never includes your audio), then speak again."
        case .engineFailed(let detail):
            return "On-device transcription stopped: \(detail)"
        }
    }
}

/// Picks the best on-device speech engine for a language. It never uses a server recognizer: if
/// nothing on-device can handle the language, the capture fails with an explanation (no silent
/// fallback, spec: Speech and organizers).
enum LiveSpeechEngineFactory {
    struct Status: Sendable, Equatable {
        var summary: String
        var canDownloadBetterModel: Bool
        var isReady: Bool
    }

    static func make(
        language: CaptureLanguage,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> any LiveOnDeviceSpeechTranscriber {
        if #available(iOS 26.0, *) {
            if let engine = try await AnalyzerLiveTranscriber.make(language: language, onPartial: onPartial) {
                return engine
            }
        }
        do {
            return try LegacyLiveTranscriber.make(language: language, onPartial: onPartial)
        } catch LiveSpeechError.noOnDeviceEngine(let detail) {
            // Never a server recognizer: point at the one-time model download when there is one.
            if await status(for: language).canDownloadBetterModel {
                throw LiveSpeechError.modelNotDownloaded(language)
            }
            throw LiveSpeechError.noOnDeviceEngine(detail)
        }
    }

    /// Human-readable availability for the Speak screen and Capture settings. `isReady` means a
    /// capture in this language can be transcribed on this iPhone right now.
    static func status(for language: CaptureLanguage) async -> Status {
        let legacyReady = SFSpeechRecognizer(locale: language.locale)?.supportsOnDeviceRecognition == true
        if #available(iOS 26.0, *) {
            var transcriber: AssetInventory.Status?
            var dictation: AssetInventory.Status?
            if SpeechTranscriber.isAvailable,
               let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language.locale) {
                transcriber = await AssetInventory.status(forModules: [SpeechTranscriber(locale: locale, preset: .progressiveTranscription)])
            }
            if let locale = await DictationTranscriber.supportedLocale(equivalentTo: language.locale) {
                dictation = await AssetInventory.status(forModules: [DictationTranscriber(locale: locale, preset: .progressiveLongDictation)])
            }
            let fallbackReady = dictation == .installed || legacyReady
            if transcriber == .installed {
                return Status(summary: "SpeechAnalyzer model installed for \(language.label).", canDownloadBetterModel: false, isReady: true)
            }
            if transcriber == .downloading || (dictation == .downloading && !fallbackReady) {
                return Status(summary: "Downloading the on-device speech model for \(language.label)…", canDownloadBetterModel: false, isReady: fallbackReady)
            }
            if transcriber == .supported {
                return Status(
                    summary: fallbackReady
                        ? "A better on-device model for \(language.label) can be downloaded. Until then on-device dictation is used."
                        : "The on-device speech model for \(language.label) needs a one-time download.",
                    canDownloadBetterModel: true,
                    isReady: fallbackReady
                )
            }
            if dictation == .installed {
                return Status(summary: "On-device dictation installed for \(language.label).", canDownloadBetterModel: false, isReady: true)
            }
            if dictation == .supported {
                return Status(
                    summary: legacyReady
                        ? "On-device dictation for \(language.label) can be downloaded."
                        : "On-device dictation for \(language.label) needs a one-time download.",
                    canDownloadBetterModel: true,
                    isReady: legacyReady
                )
            }
        }
        if legacyReady {
            return Status(summary: "On-device speech recognition available for \(language.label).", canDownloadBetterModel: false, isReady: true)
        }
        return Status(
            summary: "No on-device speech model for \(language.label) yet. \(addDictationLanguageAdvice(for: language))",
            canDownloadBetterModel: false,
            isReady: false
        )
    }

    static func addDictationLanguageAdvice(for language: CaptureLanguage) -> String {
        let add = "Add the language under Settings › General › Keyboard › Dictation Languages"
        return language == .englishIndia ? "\(add)." : "\(add), or switch the capture language to English (India)."
    }

    /// Downloads the on-device model for the language (Apple-hosted assets, never audio). Started only
    /// from the button in Capture settings.
    static func downloadModel(for language: CaptureLanguage) async throws {
        guard #available(iOS 26.0, *) else { return }
        var module: (any SpeechModule)?
        if SpeechTranscriber.isAvailable,
           let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language.locale) {
            let candidate = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            if await AssetInventory.status(forModules: [candidate]) == .supported { module = candidate }
        }
        if module == nil, let locale = await DictationTranscriber.supportedLocale(equivalentTo: language.locale) {
            let candidate = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
            if await AssetInventory.status(forModules: [candidate]) == .supported { module = candidate }
        }
        guard let module else { return }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
    }
}

/// Waits for `operation` or `seconds`, whichever comes first, without waiting for the slower one.
func awaitAtMost(seconds: Double, _ operation: @escaping @Sendable () async -> Void) async {
    let gate = OnceGate()
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        Task {
            await operation()
            if gate.claim() { continuation.resume() }
        }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if gate.claim() { continuation.resume() }
        }
    }
}

final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// Lets an escaping, possibly `@Sendable` converter input block flip a flag.
private final class ConsumedFlag: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    var consumed = false

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}

/// SpeechAnalyzer with SpeechTranscriber (or DictationTranscriber for locales the new model doesn't
/// cover). Audio is converted to the analyzer's preferred format as it arrives.
@available(iOS 26.0, *)
final class AnalyzerLiveTranscriber: LiveOnDeviceSpeechTranscriber, @unchecked Sendable {
    let producerId: String
    let engineLabel: String

    private let analyzer: SpeechAnalyzer
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let inputStream: AsyncStream<AnalyzerInput>
    private let targetFormat: AVAudioFormat
    private let onPartial: @Sendable (String) -> Void
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var converterSource: AVAudioFormat?
    private var finalized = ""
    private var volatile = ""
    private var failure: Error?
    private var ended = false
    private var resultsTask: Task<Void, Never>?

    private init(
        module: any SpeechModule,
        targetFormat: AVAudioFormat,
        producerId: String,
        engineLabel: String,
        onPartial: @escaping @Sendable (String) -> Void
    ) {
        self.producerId = producerId
        self.engineLabel = engineLabel
        self.targetFormat = targetFormat
        self.onPartial = onPartial
        analyzer = SpeechAnalyzer(modules: [module])
        (inputStream, input) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
    }

    static func make(
        language: CaptureLanguage,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> AnalyzerLiveTranscriber? {
        let transcriberLocale = SpeechTranscriber.isAvailable
            ? await SpeechTranscriber.supportedLocale(equivalentTo: language.locale)
            : nil
        speechLog.info("SpeechTranscriber available=\(SpeechTranscriber.isAvailable) locale=\(transcriberLocale?.identifier ?? "none", privacy: .public)")
        if let locale = transcriberLocale {
            let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            let assets = await AssetInventory.status(forModules: [module])
            let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
            speechLog.info("SpeechTranscriber assets=\(String(describing: assets), privacy: .public) format=\(format?.description ?? "nil", privacy: .public)")
            if assets == .installed, let format {
                let engine = AnalyzerLiveTranscriber(
                    module: module,
                    targetFormat: format,
                    producerId: "apple-speechanalyzer-ondevice",
                    engineLabel: "SpeechAnalyzer",
                    onPartial: onPartial
                )
                engine.resultsTask = Task { [weak engine] in
                    do {
                        for try await result in module.results {
                            engine?.receive(String(result.text.characters), isFinal: result.isFinal)
                        }
                    } catch {
                        engine?.receive(failure: error)
                    }
                }
                try await engine.begin()
                return engine
            }
        }
        let dictationLocale = await DictationTranscriber.supportedLocale(equivalentTo: language.locale)
        speechLog.info("DictationTranscriber locale=\(dictationLocale?.identifier ?? "none", privacy: .public)")
        if let locale = dictationLocale {
            let module = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
            let assets = await AssetInventory.status(forModules: [module])
            let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
            speechLog.info("DictationTranscriber assets=\(String(describing: assets), privacy: .public) format=\(format?.description ?? "nil", privacy: .public)")
            let reserved = await AssetInventory.reservedLocales
            let formats = await module.availableCompatibleAudioFormats
            speechLog.info("reserved=\(reserved.map(\.identifier).joined(separator: ","), privacy: .public) max=\(AssetInventory.maximumReservedLocales) formats=\(formats.map(\.description).joined(separator: " | "), privacy: .public)")
            if assets == .installed, let format {
                let engine = AnalyzerLiveTranscriber(
                    module: module,
                    targetFormat: format,
                    producerId: "apple-dictation-ondevice",
                    engineLabel: "On-device dictation",
                    onPartial: onPartial
                )
                engine.resultsTask = Task { [weak engine] in
                    do {
                        for try await result in module.results {
                            engine?.receive(String(result.text.characters), isFinal: result.isFinal)
                        }
                    } catch {
                        engine?.receive(failure: error)
                    }
                }
                try await engine.begin()
                return engine
            }
        }
        return nil
    }

    private func begin() async throws {
        do {
            try await analyzer.prepareToAnalyze(in: targetFormat)
            try await analyzer.start(inputSequence: inputStream)
        } catch {
            input.finish()
            resultsTask?.cancel()
            throw LiveSpeechError.engineFailed(error.localizedDescription)
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !ended, buffer.frameLength > 0 else { return }
        if converter == nil || converterSource != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
            converterSource = buffer.format
        }
        guard let converter else { return }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        // The input block runs synchronously inside convert(to:error:withInputFrom:).
        let flag = ConsumedFlag(buffer: buffer)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if flag.consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            flag.consumed = true
            inputStatus.pointee = .haveData
            return flag.buffer
        }
        if status != .error, output.frameLength > 0 {
            input.yield(AnalyzerInput(buffer: output))
        }
    }

    func finish() async throws -> String {
        lock.withLock { ended = true }
        input.finish()
        do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            receive(failure: error)
        }
        if let resultsTask {
            await awaitAtMost(seconds: 4) { await resultsTask.value }
            resultsTask.cancel()
        }
        let (text, failure) = lock.withLock {
            ((finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines), self.failure)
        }
        if text.isEmpty, let failure {
            throw LiveSpeechError.engineFailed(failure.localizedDescription)
        }
        return text
    }

    func cancel() {
        lock.lock()
        ended = true
        lock.unlock()
        input.finish()
        resultsTask?.cancel()
        let analyzer = analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }

    private func receive(_ text: String, isFinal: Bool) {
        lock.lock()
        if isFinal {
            finalized += text
            volatile = ""
        } else {
            volatile = text
        }
        let current = (finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines)
        lock.unlock()
        onPartial(current)
    }

    private func receive(failure error: Error) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
    }

}

/// `SFSpeechRecognizer` with `requiresOnDeviceRecognition`, for iOS 18–25 and for languages the
/// SpeechAnalyzer models don't cover.
final class LegacyLiveTranscriber: LiveOnDeviceSpeechTranscriber, @unchecked Sendable {
    let producerId = "apple-speech-ondevice"
    let engineLabel = "On-device speech recognition"

    private let request = SFSpeechAudioBufferRecognitionRequest()
    private let onPartial: @Sendable (String) -> Void
    private let lock = NSLock()
    private var task: SFSpeechRecognitionTask?
    private var latest = ""
    private var isFinal = false
    private var failure: Error?
    private var finalWaiters: [CheckedContinuation<Void, Never>] = []

    private init(recognizer: SFSpeechRecognizer, onPartial: @escaping @Sendable (String) -> Void) {
        self.onPartial = onPartial
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            self?.handle(result: result, error: error)
        }
    }

    static func make(
        language: CaptureLanguage,
        onPartial: @escaping @Sendable (String) -> Void
    ) throws -> LegacyLiveTranscriber {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw LiveSpeechError.speechRecognitionDenied
        }
        let recognizer = SFSpeechRecognizer(locale: language.locale)
        speechLog.info("SFSpeechRecognizer onDevice=\(recognizer?.supportsOnDeviceRecognition ?? false) available=\(recognizer?.isAvailable ?? false)")
        guard let recognizer, recognizer.supportsOnDeviceRecognition else {
            throw LiveSpeechError.noOnDeviceEngine(
                "There's no on-device speech model for \(language.label) on this iPhone, and Mera Saathi never sends your voice to a server. \(LiveSpeechEngineFactory.addDictationLanguageAdvice(for: language))"
            )
        }
        guard recognizer.isAvailable else {
            throw LiveSpeechError.noOnDeviceEngine("On-device speech recognition is busy or unavailable right now. Try again in a moment.")
        }
        return LegacyLiveTranscriber(recognizer: recognizer, onPartial: onPartial)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        request.append(buffer)
    }

    func finish() async throws -> String {
        request.endAudio()
        await awaitAtMost(seconds: 4) { await self.waitForFinal() }
        let (text, failure, waiters) = lock.withLock {
            let waiters = finalWaiters
            finalWaiters = []
            return (latest.trimmingCharacters(in: .whitespacesAndNewlines), self.failure, waiters)
        }
        waiters.forEach { $0.resume() }
        task?.finish()
        if text.isEmpty, let failure, !Self.isNoSpeech(failure) {
            throw LiveSpeechError.engineFailed(failure.localizedDescription)
        }
        return text
    }

    func cancel() {
        task?.cancel()
        lock.lock()
        let waiters = finalWaiters
        finalWaiters = []
        lock.unlock()
        waiters.forEach { $0.resume() }
    }

    private func waitForFinal() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if isFinal || failure != nil {
                lock.unlock()
                continuation.resume()
                return
            }
            finalWaiters.append(continuation)
            lock.unlock()
        }
    }

    private func handle(result: SFSpeechRecognitionResult?, error: Error?) {
        lock.lock()
        if let result {
            latest = result.bestTranscription.formattedString
            if result.isFinal { isFinal = true }
        }
        if let error, failure == nil { failure = error }
        let text = latest
        var waiters: [CheckedContinuation<Void, Never>] = []
        if isFinal || failure != nil {
            waiters = finalWaiters
            finalWaiters = []
        }
        lock.unlock()
        if result != nil { onPartial(text) }
        waiters.forEach { $0.resume() }
    }

    /// "No speech detected" is an empty capture, not an engine failure.
    private static func isNoSpeech(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == "kAFAssistantErrorDomain" && (ns.code == 1110 || ns.code == 203)
    }
}

/// Sits between the audio source and the engine: meters every buffer and queues audio until the
/// engine is ready, so nothing said right after the press is lost while the model loads. When Speak
/// keeps audio, it also encodes a compressed copy in memory as the audio arrives; that copy reaches disk
/// only encrypted, with the capture's transcript.
final class CaptureAudioRelay: @unchecked Sendable {
    let meter = CaptureLevelMeter()
    private let lock = NSLock()
    private var pending: [AVAudioPCMBuffer] = []
    private var pendingFrames: AVAudioFramePosition = 0
    private var sink: (any LiveOnDeviceSpeechTranscriber)?
    private var closed = false
    private let playback: InMemoryAacCaptureWriter?
    private(set) var framesReceived: AVAudioFramePosition = 0
    private(set) var sampleRate: Double = 0

    init(keepsAudio: Bool = false) {
        playback = keepsAudio ? try? InMemoryAacCaptureWriter() : nil
    }

    func receive(_ buffer: AVAudioPCMBuffer) {
        meter.record(buffer)
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        framesReceived += AVAudioFramePosition(buffer.frameLength)
        sampleRate = buffer.format.sampleRate
        if let playback {
            playback.appendMono16kSamples(playback.extract16kMonoSamples(from: buffer))
        }
        if let sink {
            sink.append(buffer)
            return
        }
        // Keep at most about a minute while the engine loads.
        guard pendingFrames < AVAudioFramePosition(buffer.format.sampleRate * 60),
              let copy = Self.copy(buffer) else { return }
        pending.append(copy)
        pendingFrames += AVAudioFramePosition(copy.frameLength)
    }

    func attach(_ engine: any LiveOnDeviceSpeechTranscriber) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        for buffer in pending {
            engine.append(buffer)
        }
        pending = []
        pendingFrames = 0
        sink = engine
    }

    /// The compressed audio heard so far, for a checkpoint; nil when Speak doesn't keep audio.
    func playbackSoFar() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let data = playback?.encodedSoFar(), !data.isEmpty else { return nil }
        return data
    }

    /// Takes no more audio. Returns the capture's compressed audio the first time; nil when Speak
    /// doesn't keep audio.
    @discardableResult
    func close() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let wasOpen = !closed
        closed = true
        pending = []
        sink = nil
        guard wasOpen, let data = playback?.flushAndReset(), !data.isEmpty else { return nil }
        return data
    }

    var durationMs: Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard sampleRate > 0 else { return 0 }
        return Int64(Double(framesReceived) / sampleRate * 1000)
    }

    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let channels = Int(buffer.format.channelCount)
        if let src = buffer.floatChannelData, let dst = copy.floatChannelData {
            for c in 0..<(buffer.format.isInterleaved ? 1 : channels) {
                let count = Int(buffer.frameLength) * (buffer.format.isInterleaved ? channels : 1)
                dst[c].update(from: src[c], count: count)
            }
        } else if let src = buffer.int16ChannelData, let dst = copy.int16ChannelData {
            for c in 0..<(buffer.format.isInterleaved ? 1 : channels) {
                let count = Int(buffer.frameLength) * (buffer.format.isInterleaved ? channels : 1)
                dst[c].update(from: src[c], count: count)
            }
        } else {
            return nil
        }
        return copy
    }
}
