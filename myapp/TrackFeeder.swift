import AVFoundation
import Accelerate

/// One second (or so) of audio: three equal-length mono buffers for the spatial path, plus the untouched stereo
/// signal for plain-stereo playback.
struct FeedChunk {
    let bass: AVAudioPCMBuffer
    let left: AVAudioPCMBuffer
    let right: AVAudioPCMBuffer
    let original: AVAudioPCMBuffer            // the decoded buffer itself (kept alive here)
    let originalRightChannel: Int             // 1 for stereo, 0 for a mono file

    var originalLeftPointer: UnsafePointer<Float>? { original.floatChannelData.map { UnsafePointer($0[0]) } }
    var originalRightPointer: UnsafePointer<Float>? { original.floatChannelData.map { UnsafePointer($0[originalRightChannel]) } }
}

enum FeederError: Error {
    case cannotCreateConverter
    case cannotCreateBuffer
    case conversionFailed
}

/// Reads a file and splits it into bass + left highs + right highs at the engine's sample rate.
/// Use from ONE serial queue only.
///
/// Quality:
///  - Same sample rate as the engine (the usual 44.1 kHz FLAC): NO conversion at all. The decoded samples
///    are used bit-for-bit (16-bit FLAC -> 32-bit float is exact).
///  - Different rate: the highest-quality "Mastering" sample-rate converter.
final class TrackFeeder {
    let duration: Double

    private let file: AVAudioFile
    private let engineSampleRate: Double
    private let stereoFormat: AVAudioFormat
    private let monoFormat: AVAudioFormat
    private let converter: AVAudioConverter?          // nil = transparent path
    private let chunkFrames: AVAudioFrameCount
    private var splitter: BandSplitter
    private var reachedEnd = false

    init(url: URL, engineSampleRate: Double, crossoverHz: Double, chunkSeconds: Double = 1.0) throws {
        let file = try AVAudioFile(forReading: url)
        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: engineSampleRate, channels: 2),
              let mono = AVAudioFormat(standardFormatWithSampleRate: engineSampleRate, channels: 1)
        else { throw FeederError.cannotCreateConverter }

        let sameRate = abs(file.processingFormat.sampleRate - engineSampleRate) < 0.5
        var converter: AVAudioConverter?
        if !sameRate {
            guard let c = AVAudioConverter(from: file.processingFormat, to: stereo) else {
                throw FeederError.cannotCreateConverter
            }
            c.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            c.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            converter = c
        }

        self.file = file
        self.engineSampleRate = engineSampleRate
        self.stereoFormat = stereo
        self.monoFormat = mono
        self.converter = converter
        self.chunkFrames = AVAudioFrameCount(chunkSeconds * engineSampleRate)
        self.splitter = BandSplitter(crossoverHz: crossoverHz, sampleRate: engineSampleRate)
        self.duration = Double(file.length) / file.processingFormat.sampleRate

        let path = sameRate
            ? "transparent, no sample-rate conversion"
            : "converting \(Int(file.processingFormat.sampleRate)) -> \(Int(engineSampleRate)) Hz (Mastering quality)"
        DiagnosticsLogger.shared.event("FEED", "opened \(url.lastPathComponent): "
            + "\(Int(file.processingFormat.sampleRate))Hz/\(file.processingFormat.channelCount)ch, "
            + "duration=\(String(format: "%.1f", duration))s, \(path)")
    }

    /// Jump to a time and reset all filter/converter state.
    func seek(toSeconds t: Double, crossoverHz: Double) {
        let clamped = max(0, min(t, duration))
        file.framePosition = AVAudioFramePosition(clamped * file.processingFormat.sampleRate)
        converter?.reset()
        splitter = BandSplitter(crossoverHz: crossoverHz, sampleRate: engineSampleRate)
        reachedEnd = clamped >= duration - 0.001
    }

    /// Next chunk, or nil at end of file.
    func nextChunk() throws -> FeedChunk? {
        if reachedEnd { return nil }
        let started = DispatchTime.now().uptimeNanoseconds
        if let converter { return try convertedChunk(converter, started: started) }
        return try transparentChunk(started: started)
    }

    // MARK: Transparent path (same sample rate)

    private func transparentChunk(started: UInt64) throws -> FeedChunk? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames),
              let data = buffer.floatChannelData else { throw FeederError.cannotCreateBuffer }
        try file.read(into: buffer, frameCount: chunkFrames)

        let n = Int(buffer.frameLength)
        if n == 0 { reachedEnd = true; return nil }
        if n < Int(chunkFrames) { reachedEnd = true }              // short read = last chunk

        let left = data[0]
        let right = buffer.format.channelCount > 1 ? data[1] : data[0]     // mono file: same signal in both
        return try split(left: left, right: right, frames: n, original: buffer,
                         rightChannel: buffer.format.channelCount > 1 ? 1 : 0, started: started)
    }

    // MARK: Converted path (different sample rate)

    private func convertedChunk(_ converter: AVAudioConverter, started: UInt64) throws -> FeedChunk? {
        guard let stereo = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: chunkFrames)
        else { throw FeederError.cannotCreateBuffer }

        let inFormat = file.processingFormat
        var readError: Error?
        var convError: NSError?

        let status = converter.convert(to: stereo, error: &convError) { packetCount, outStatus in
            guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: packetCount) else {
                outStatus.pointee = .noDataNow
                return nil
            }
            do { try self.file.read(into: inBuf, frameCount: packetCount) }
            catch {
                readError = error
                outStatus.pointee = .noDataNow
                return nil
            }
            if inBuf.frameLength == 0 {
                outStatus.pointee = .endOfStream
                return nil
            }
            outStatus.pointee = .haveData
            return inBuf
        }

        if status == .error { throw convError ?? readError ?? FeederError.conversionFailed }
        if status == .endOfStream { reachedEnd = true }

        let n = Int(stereo.frameLength)
        if n == 0 { reachedEnd = true; return nil }
        guard let src = stereo.floatChannelData else { throw FeederError.cannotCreateBuffer }
        return try split(left: src[0], right: src[1], frames: n, original: stereo, rightChannel: 1, started: started)
    }

    // MARK: Band split (shared)

    private func split(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames n: Int,
                       original: AVAudioPCMBuffer, rightChannel: Int, started: UInt64) throws -> FeedChunk {
        guard let bass = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(n)),
              let lows = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(n)),
              let highs = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(n)),
              let b = bass.floatChannelData, let l = lows.floatChannelData, let r = highs.floatChannelData
        else { throw FeederError.cannotCreateBuffer }

        bass.frameLength = AVAudioFrameCount(n)
        lows.frameLength = AVAudioFrameCount(n)
        highs.frameLength = AVAudioFrameCount(n)

        splitter.process(left: left, right: right, frames: n, bassOut: b[0], leftOut: l[0], rightOut: r[0])

        var rb: Float = 0, rl: Float = 0, rr: Float = 0
        vDSP_rmsqv(b[0], 1, &rb, vDSP_Length(n))
        vDSP_rmsqv(l[0], 1, &rl, vDSP_Length(n))
        vDSP_rmsqv(r[0], 1, &rr, vDSP_Length(n))
        let db: (Float) -> Double = { Double(20 * log10(max($0, 1e-6))) }
        DiagnosticsLogger.shared.gauge("FEED.bass_db", db(rb))
        DiagnosticsLogger.shared.gauge("FEED.left_db", db(rl))
        DiagnosticsLogger.shared.gauge("FEED.right_db", db(rr))
        DiagnosticsLogger.shared.sample("FEED.chunk_ms", Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6)
        return FeedChunk(bass: bass, left: lows, right: highs, original: original, originalRightChannel: rightChannel)
    }
}
