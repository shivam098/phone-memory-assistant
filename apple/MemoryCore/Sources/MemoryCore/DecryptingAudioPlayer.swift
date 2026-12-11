import AVFoundation
import Foundation

/// Plays encrypted retained audio chunks strictly from decrypted in-memory Data,
/// never writing temporary plaintext audio files to disk.
public final class DecryptingAudioPlayer: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var player: AVAudioPlayer?
    private var activeSourceId: UUID?
    private var activeChunkStartMs: Int64 = 0
    #if os(iOS)
    /// Whether this player activated the shared audio session (and so may deactivate it). A capture's
    /// session is never deactivated here.
    private var activatedSession = false
    #endif
    /// Called on the main queue with the source whose playback reached its end or couldn't be decoded.
    public var onFinish: (@Sendable (UUID?) -> Void)?

    public override init() {
        super.init()
    }

    public var isPlaying: Bool {
        lock.lock()
        defer { lock.unlock() }
        return player?.isPlaying ?? false
    }

    /// The source being played, if any.
    public var playingSourceId: UUID? {
        lock.lock()
        defer { lock.unlock() }
        return player == nil ? nil : activeSourceId
    }

    public var currentSourcePositionMs: Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard let player else { return 0 }
        return activeChunkStartMs + Int64(player.currentTime * 1000.0)
    }

    /// Decrypts the retained audio chunk covering `offsetMs` in memory and seeks directly to `offsetMs`.
    public func play(source: Source, vault: EncryptedVault, offsetMs: Int64, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws {
        guard source.audioAvailability(for: offsetMs, nowMs: nowMs) == .available else {
            throw VaultError.missingAudioChunk("Audio for this passage is not available (expired or not retained).")
        }
        let chunk = source.retainedAudio.first { offsetMs >= $0.startMs && offsetMs <= $0.endMs }
            ?? source.retainedAudio.first { offsetMs < $0.startMs }
            ?? source.retainedAudio.last
        guard let targetChunk = chunk else {
            throw VaultError.missingAudioChunk("No retained audio chunk covers offset \(offsetMs) ms.")
        }

        let decryptedData = try vault.decryptRetainedAudioInMemory(sourceId: source.id, sequence: targetChunk.sequence)
        let audioPlayer = try AVAudioPlayer(data: decryptedData)
        audioPlayer.delegate = self
        audioPlayer.prepareToPlay()
        let relativeSec = max(0.0, Double(offsetMs - targetChunk.startMs) / 1000.0)
        if relativeSec < audioPlayer.duration {
            audioPlayer.currentTime = relativeSec
        }

        lock.lock()
        player?.stop()
        player = audioPlayer
        activeSourceId = source.id
        activeChunkStartMs = targetChunk.startMs
        let started: Bool
        do {
            try activateSessionLocked()
            started = audioPlayer.play()
        } catch {
            lock.unlock()
            stop()
            throw error
        }
        lock.unlock()

        if !started {
            stop()
            throw VaultError.missingAudioChunk("Audio output could not start decrypted stream playback.")
        }
    }

    public func stop() {
        lock.lock()
        player?.stop()
        player = nil
        activeSourceId = nil
        activeChunkStartMs = 0
        releaseSessionLocked()
        lock.unlock()
    }

    /// Playback has the session to itself: a capture stops playback before it starts listening.
    private func activateSessionLocked() throws {
        #if os(iOS)
        guard !activatedSession else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        activatedSession = true
        #endif
    }

    private func releaseSessionLocked() {
        #if os(iOS)
        guard activatedSession else { return }
        activatedSession = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        #endif
    }

    public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finished(player)
    }

    public func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        finished(player)
    }

    private func finished(_ ended: AVAudioPlayer) {
        lock.lock()
        guard ended === player else {
            lock.unlock()
            return
        }
        let finishedId = activeSourceId
        player = nil
        activeSourceId = nil
        activeChunkStartMs = 0
        releaseSessionLocked()
        let callback = onFinish
        lock.unlock()
        if let callback {
            DispatchQueue.main.async { callback(finishedId) }
        }
    }
}

/// Lightweight PCM speech activity detector used by Companion capture before or alongside Core ML / ONNX VAD.
public enum SpeechEnergyDetector {
    /// Evaluates RMS energy and zero-crossing rate on 16 kHz mono Float32 PCM samples.
    public static func containsSpeech(samples: UnsafeBufferPointer<Float>, rmsThreshold: Float = 0.014) -> Bool {
        guard !samples.isEmpty else { return false }
        var sumSq: Float = 0
        var zeroCrossings = 0
        var prev = samples[0]
        for s in samples {
            sumSq += s * s
            if (s >= 0 && prev < 0) || (s < 0 && prev >= 0) {
                zeroCrossings += 1
            }
            prev = s
        }
        let rms = sqrt(sumSq / Float(samples.count))
        guard rms >= rmsThreshold else { return false }
        let zcr = Float(zeroCrossings) / Float(samples.count)
        return zcr > 0.005 && zcr < 0.48
    }
}
