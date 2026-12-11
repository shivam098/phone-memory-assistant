import AVFoundation
import Foundation

/// Converts arbitrary hardware input `AVAudioPCMBuffer` buffers into 16 kHz mono PCM for VAD/bookmarks
/// and encodes kept speech/session frames into 28 kbps AAC-LC ADTS `Data` strictly in RAM (zero plaintext temp files).
public final class InMemoryAacCaptureWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let targetPcmFormat: AVAudioFormat
    private let aacEncoder: AVAudioConverter
    private let aacFormat: AVAudioFormat
    private var pcmResampler: AVAudioConverter?
    private var lastSourceFormatSampleRate: Double = 0
    private var lastSourceChannels: AVAudioChannelCount = 0
    private var residualMonoSamples: [Float] = []
    private var adtsBuffer = Data()

    public init(bitrateBps: Int = 28_000) throws {
        guard let pcmFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(kSampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw VaultError.corruptedRecord("Unable to construct 16 kHz mono PCM format.")
        }
        self.targetPcmFormat = pcmFmt

        var aacDesc = AudioStreamBasicDescription(
            mSampleRate: Double(kSampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let outAacFmt = AVAudioFormat(streamDescription: &aacDesc),
              let conv = AVAudioConverter(from: pcmFmt, to: outAacFmt) else {
            throw VaultError.corruptedRecord("Unable to initialize in-memory AAC-LC converter.")
        }
        conv.bitRate = bitrateBps
        self.aacFormat = outAacFmt
        self.aacEncoder = conv
    }

    /// Resamples `inputBuffer` to 16 kHz mono Float32 samples for VAD & sample counting.
    public func extract16kMonoSamples(from inputBuffer: AVAudioPCMBuffer) -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        guard inputBuffer.frameLength > 0 else { return [] }
        let srcFmt = inputBuffer.format
        if abs(srcFmt.sampleRate - Double(kSampleRate)) < 1.0 && srcFmt.channelCount == 1 && srcFmt.commonFormat == .pcmFormatFloat32,
           let ptr = inputBuffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: ptr, count: Int(inputBuffer.frameLength)))
        }

        if pcmResampler == nil || lastSourceFormatSampleRate != srcFmt.sampleRate || lastSourceChannels != srcFmt.channelCount {
            pcmResampler = AVAudioConverter(from: srcFmt, to: targetPcmFormat)
            lastSourceFormatSampleRate = srcFmt.sampleRate
            lastSourceChannels = srcFmt.channelCount
        }
        guard let resampler = pcmResampler else { return [] }

        let ratio = Double(kSampleRate) / max(srcFmt.sampleRate, 1.0)
        let cap = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio + 64)
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetPcmFormat, frameCapacity: max(cap, 64)) else { return [] }

        final class InputOnceBox: @unchecked Sendable {
            var consumed = false
            let buf: AVAudioPCMBuffer
            init(_ buf: AVAudioPCMBuffer) { self.buf = buf }
        }
        let box = InputOnceBox(inputBuffer)
        var convError: NSError?
        _ = resampler.convert(to: outBuf, error: &convError) { _, outStatus in
            if box.consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            box.consumed = true
            outStatus.pointee = .haveData
            return box.buf
        }
        guard convError == nil, outBuf.frameLength > 0, let ptr = outBuf.floatChannelData?[0] else {
            return []
        }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(outBuf.frameLength)))
    }

    /// Appends 16 kHz mono samples into the in-memory AAC-LC ADTS stream.
    public func appendMono16kSamples(_ samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        guard !samples.isEmpty else { return }
        residualMonoSamples.append(contentsOf: samples)
        encodeAvailableFramesLocked(flushPartial: false)
    }

    /// Flushes remaining PCM samples (zero-padded to 1024 AAC frame boundary), resets the buffer, and returns ADTS AAC bytes.
    public func flushAndReset() -> Data {
        lock.lock()
        defer { lock.unlock() }
        if !residualMonoSamples.isEmpty {
            let rem = residualMonoSamples.count % 1024
            if rem != 0 {
                residualMonoSamples.append(contentsOf: repeatElement(Float(0), count: 1024 - rem))
            }
            encodeAvailableFramesLocked(flushPartial: true)
        }
        let out = adtsBuffer
        adtsBuffer = Data()
        residualMonoSamples.removeAll(keepingCapacity: true)
        aacEncoder.reset()
        return out
    }

    public var currentEncodedByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return adtsBuffer.count
    }

    /// The ADTS AAC encoded so far, without flushing: a snapshot of a capture that is still going (the
    /// last few milliseconds not yet filling an AAC frame are left out).
    public func encodedSoFar() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return adtsBuffer
    }

    private func encodeAvailableFramesLocked(flushPartial: Bool) {
        while residualMonoSamples.count >= 1024 {
            let chunk = Array(residualMonoSamples.prefix(1024))
            residualMonoSamples.removeFirst(1024)
            guard let pcmBuf = AVAudioPCMBuffer(pcmFormat: targetPcmFormat, frameCapacity: 1024),
                  let dst = pcmBuf.floatChannelData?[0] else { break }
            chunk.withUnsafeBufferPointer { src in
                dst.update(from: src.baseAddress!, count: 1024)
            }
            pcmBuf.frameLength = 1024

            let maxPacketSize = max(Int(aacEncoder.maximumOutputPacketSize), 768)
            let compressed = AVAudioCompressedBuffer(format: aacFormat, packetCapacity: 4, maximumPacketSize: maxPacketSize)

            final class PcmFeedBox: @unchecked Sendable {
                var fed = false
                let buf: AVAudioPCMBuffer
                init(_ buf: AVAudioPCMBuffer) { self.buf = buf }
            }
            let feed = PcmFeedBox(pcmBuf)
            var err: NSError?
            let status = aacEncoder.convert(to: compressed, error: &err) { _, outStatus in
                if feed.fed {
                    outStatus.pointee = flushPartial ? .endOfStream : .noDataNow
                    return nil
                }
                feed.fed = true
                outStatus.pointee = .haveData
                return feed.buf
            }
            guard err == nil, status != .error, compressed.byteLength > 0 else { continue }

            let rawPtr = compressed.data.assumingMemoryBound(to: UInt8.self)
            if let descs = compressed.packetDescriptions, compressed.packetCount > 0 {
                for i in 0..<Int(compressed.packetCount) {
                    let desc = descs[i]
                    let pktLen = Int(desc.mDataByteSize)
                    let pktOffset = Int(desc.mStartOffset)
                    guard pktLen > 0 else { continue }
                    adtsBuffer.append(Self.makeAdtsHeader(packetPayloadLength: pktLen))
                    adtsBuffer.append(rawPtr.advanced(by: pktOffset), count: pktLen)
                }
            } else {
                let pktLen = Int(compressed.byteLength)
                adtsBuffer.append(Self.makeAdtsHeader(packetPayloadLength: pktLen))
                adtsBuffer.append(rawPtr, count: pktLen)
            }
        }
    }

    /// 7-byte MPEG-4 AAC-LC ADTS header for 16,000 Hz (freqIdx = 8), mono (chanCfg = 1).
    private static func makeAdtsHeader(packetPayloadLength: Int) -> Data {
        let fullLength = packetPayloadLength + 7
        let profile = 2 // AAC-LC = 2 -> (profile - 1) = 1
        let freqIdx = 8 // 16,000 Hz
        let chanCfg = 1 // Mono
        var header = [UInt8](repeating: 0, count: 7)
        header[0] = 0xFF
        header[1] = 0xF9 // MPEG-4, Layer 0, no CRC
        header[2] = UInt8(((profile - 1) << 6) | (freqIdx << 2) | (chanCfg >> 2))
        header[3] = UInt8(((chanCfg & 3) << 6) | ((fullLength >> 11) & 0x03))
        header[4] = UInt8((fullLength >> 3) & 0xFF)
        header[5] = UInt8(((fullLength & 7) << 5) | 0x1F)
        header[6] = 0xFC
        return Data(header)
    }
}
