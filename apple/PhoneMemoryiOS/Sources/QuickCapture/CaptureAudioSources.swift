import AVFoundation
import Foundation

/// Where capture audio comes from. Buffers are handed to the speech engine as they arrive and are never
/// written to disk as they are; when Speak keeps audio, only a compressed, encrypted copy is saved with
/// the transcript (`CaptureAudioRelay`).
protocol CaptureAudioSource: AnyObject, Sendable {
    /// `onEnd`: the audio ended (the DEBUG file finished). `onInterrupted`: the input stopped by
    /// itself, with the reason to show.
    func start(
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onEnd: @escaping @Sendable () -> Void,
        onInterrupted: @escaping @Sendable (String) -> Void
    ) throws
    func stop()
}

enum CaptureAudioError: LocalizedError {
    case noInput
    case unreadableFile(String)

    var errorDescription: String? {
        switch self {
        case .noInput: return "No microphone input is available."
        case .unreadableFile(let detail): return "Couldn't read the debug audio file: \(detail)"
        }
    }
}

/// The microphone through `AVAudioEngine`. Deliberately not actor-isolated so the tap closure runs on
/// the audio thread without a main-actor isolation check.
final class MicrophoneAudioSource: CaptureAudioSource, @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var configurationObserver: NSObjectProtocol?

    func start(
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onEnd: @escaping @Sendable () -> Void,
        onInterrupted: @escaping @Sendable (String) -> Void
    ) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptureAudioError.noInput }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            onBuffer(buffer)
        }
        // iOS stops the engine when the input's sample rate or channel count changes (a headset or
        // another microphone): no more audio arrives, so the capture has to stop.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { _ in
            onInterrupted("The microphone changed.")
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning {
            engine.stop()
        }
    }
}

#if DEBUG
/// DEBUG only (`-PMDebugAudioFile <path>`): plays a WAV file into the pipeline in real time instead of
/// the microphone, then ends the capture at the end of the file, as if the user pressed Stop.
/// With `inputChangeAfter` (`-PMDebugInputChangeAfter <seconds>`), the audio stops after that many
/// seconds and the source reports a microphone change, as the microphone's engine does.
final class DebugFileAudioSource: CaptureAudioSource, @unchecked Sendable {
    private let url: URL
    private let inputChangeAfter: Double?
    private let lock = NSLock()
    private var cancelled = false

    init(url: URL, inputChangeAfter: Double? = nil) {
        self.url = url
        self.inputChangeAfter = inputChangeAfter
    }

    func start(
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onEnd: @escaping @Sendable () -> Void,
        onInterrupted: @escaping @Sendable (String) -> Void
    ) throws {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw CaptureAudioError.unreadableFile(error.localizedDescription)
        }
        let box = FileBox(file)
        let inputChangeAfter = inputChangeAfter
        let thread = Thread { [self] in
            let file = box.file
            let format = file.processingFormat
            let chunk = AVAudioFrameCount(max(1, format.sampleRate / 10))
            // Half a second of silence first, like a real press-then-speak.
            if let lead = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk * 5) {
                lead.frameLength = chunk * 5
                if let channels = lead.floatChannelData {
                    for c in 0..<Int(format.channelCount) {
                        channels[c].update(repeating: 0, count: Int(lead.frameLength))
                    }
                }
                onBuffer(lead)
            }
            var played: Double = 0
            while !isCancelled {
                if let inputChangeAfter, played >= inputChangeAfter {
                    onInterrupted("The microphone changed.")
                    return
                }
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { break }
                do {
                    try file.read(into: buffer, frameCount: chunk)
                } catch {
                    break
                }
                if buffer.frameLength == 0 { break }
                onBuffer(buffer)
                played += Double(buffer.frameLength) / format.sampleRate
                Thread.sleep(forTimeInterval: Double(buffer.frameLength) / format.sampleRate)
            }
            if !isCancelled {
                Thread.sleep(forTimeInterval: 0.6)
                onEnd()
            }
        }
        thread.name = "pm.debug-audio-file"
        thread.start()
    }

    func stop() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// The file is only touched by the reader thread after `start` returns.
    private final class FileBox: @unchecked Sendable {
        let file: AVAudioFile
        init(_ file: AVAudioFile) { self.file = file }
    }
}
#endif

/// Peak level between UI ticks, written from the audio thread.
final class CaptureLevelMeter: @unchecked Sendable {
    /// Roughly -45 dBFS: the quietest level ever counted as speech, whatever the room's noise floor.
    static let speechThreshold: Float = 0.0056

    private let lock = NSLock()
    private var peak: Float = 0

    func record(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let samples = channels[0]
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<count {
            let v = samples[i]
            sum += v * v
        }
        let rms = (sum / Float(count)).squareRoot()
        lock.lock()
        peak = max(peak, rms)
        lock.unlock()
    }

    /// Returns the display level (0...1) and the peak RMS since the last read.
    func read() -> (level: Float, rms: Float) {
        lock.lock()
        let rms = peak
        peak = 0
        lock.unlock()
        let db = 20 * log10(max(rms, 0.000_01))
        let level = min(1, max(0, (db + 55) / 45))
        return (level, rms)
    }
}
