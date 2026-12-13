import Accelerate
import AVFAudio
import CryptoKit
import Foundation
import SFBAudioEngine
import UniformTypeIdentifiers

/// Signed full-band extrema and the absolute bass peak over the same source frames.
public struct WaveformPeak: Sendable {
    public var low: Float = .infinity
    public var high: Float = -.infinity
    public var bass: Float = 0

    mutating func include(_ other: Self) {
        low = min(low, other.low)
        high = max(high, other.high)
        bass = max(bass, other.bass)
    }
}

/// Times are relative to this track's start, including for tracks sharing a CUE album file.
public struct SourceWaveform: Sendable {
    public let id = UUID()
    public let sampleRate: Double
    public let frames: Int64
    public let framesPerPeak: Int
    let peaks: [WaveformPeak]
    public var duration: Double { Double(frames) / sampleRate }
    static let maxPeaks = 262_144

    /// A view's backing pixels never skip an intervening transient, including the final partial bucket.
    public func columns(in range: Range<Double>, count: Int) -> [WaveformPeak] {
        guard count > 0, range.lowerBound.isFinite, range.upperBound.isFinite else { return [] }
        let lower = min(duration, max(0, range.lowerBound))
        let upper = max(lower, min(duration, range.upperBound))
        guard upper > lower else { return [] }
        let scale = sampleRate / Double(framesPerPeak)
        let first = lower * scale
        let step = (upper - lower) * scale / Double(count)
        return (0..<count).map { column in
            let start = min(peaks.count - 1, Int(first + Double(column) * step))
            let end = min(peaks.count, max(start + 1, Int(ceil(first + Double(column + 1) * step))))
            var result = WaveformPeak()
            for index in start..<end { result.include(peaks[index]) }
            return result
        }
    }

    public static func read(url: URL, start: Double? = nil, end: Double? = nil) throws -> Self {
        try read(url: url, start: start, end: end, data: nil, peakLimit: maxPeaks)
    }

    private static func read(url: URL, start: Double?, end: Double?, data: Data?, peakLimit: Int,
                             consume: (AVAudioPCMBuffer, Int, Int64) throws -> Void = { _, _, _ in }) throws -> Self {
        let decoder = if let data {
            try AudioDecoder(inputSource: InputSource(data: data), detectContentType: true,
                             mimeTypeHint: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType)
        } else {
            try AudioDecoder(url: url)
        }
        try decoder.open()
        defer { try? decoder.close() }
        let format = decoder.processingFormat
        let rate = format.sampleRate
        let start = start ?? 0
        func frame(_ seconds: Double) throws -> Int64 {
            let value = (seconds * rate).rounded()
            guard value >= 0, value < Double(Int64.max) else { throw CocoaError(.fileReadCorruptFile) }
            return Int64(value)
        }
        guard rate > 0, rate < 10_000_000, format.channelCount > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let begin = try frame(start)
        let regionFrames = try end.map { try frame($0 - start) }
        guard regionFrames.map({ $0 > 0 }) ?? true else { throw CocoaError(.fileReadCorruptFile) }
        var skip = begin
        if begin > 0, decoder.supportsSeeking {
            try decoder.seek(to: begin)
            skip = 0
        }
        let capacity: AVAudioFrameCount = 16_384
        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity),
              let floats = AVAudioFormat(standardFormatWithSampleRate: rate, channels: format.channelCount),
              let converted = AVAudioPCMBuffer(pcmFormat: floats, frameCapacity: capacity)
        else { throw CocoaError(.fileReadUnknown) }
        let needsConversion = format.commonFormat != .pcmFormatFloat32
        let converter = needsConversion ? AVAudioConverter(from: format, to: floats) : nil
        guard !needsConversion || converter != nil else { throw CocoaError(.fileReadUnknown) }

        let limit = regionFrames ?? Int64.max
        let estimate = decoder.length > begin ? min(limit, decoder.length - begin) : regionFrames ?? 0
        // Normally keep 2 ms per peak. Very short clips need finer buckets so individual
        // attacks and the end of the clip do not stretch across the whole overview.
        let normalWidth = max(1, Int((rate / 500).rounded()))
        let shortWidth = estimate > 0 ? max(1, Int(estimate / 640)) : normalWidth
        var width = max(min(normalWidth, shortWidth), Int(ceil(Double(estimate) / Double(peakLimit))))
        let channels = Int(format.channelCount)
        // A 150 Hz two-pole Butterworth low-pass shows bass energy without suppressing the full-band attack.
        let k = tan(.pi * min(150 / rate, 0.45))
        let norm = 1 / (1 + sqrt(2) * k + k * k)
        let b = k * k * norm
        let coefficients = [b, 2 * b, b, 2 * (k*k - 1) * norm, (1 - sqrt(2)*k + k*k) * norm]
        guard let filter = vDSP_biquad_CreateSetup(coefficients, 1) else { throw CocoaError(.fileReadUnknown) }
        defer { vDSP_biquad_DestroySetup(filter) }
        var delays = Array(repeating: [Float](repeating: 0, count: 4), count: channels)
        var bass = [Float](repeating: 0, count: Int(capacity))
        var peaks = [WaveformPeak]()
        if estimate > 0 { peaks.reserveCapacity(min(peakLimit, Int((estimate - 1) / Int64(width)) + 1)) }
        var frames: Int64 = 0

        while frames < limit {
            try Task.checkCancellation()
            try decoder.decode(into: input, length: capacity)
            if input.frameLength == 0 { break }
            let offset = Int(min(skip, Int64(input.frameLength)))
            skip -= Int64(offset)
            let count = Int(min(limit - frames, Int64(input.frameLength) - Int64(offset)))
            guard count > 0 else { continue }
            if let converter { try converter.convert(to: converted, from: input) }
            let pcm = needsConversion ? converted : input
            guard let data = pcm.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
            try consume(pcm, count, estimate)
            let stride = pcm.format.isInterleaved ? channels : 1
            // Some compressed files do not report their final frame count until EOF.
            while (frames + Int64(count) - 1) / Int64(width) >= peakLimit {
                var coarse = [WaveformPeak]()
                coarse.reserveCapacity((peaks.count + 1) / 2)
                for i in Swift.stride(from: 0, to: peaks.count, by: 2) {
                    var peak = peaks[i]
                    if i + 1 < peaks.count { peak.include(peaks[i + 1]) }
                    coarse.append(peak)
                }
                peaks = coarse
                width *= 2
            }
            let required = Int((frames + Int64(count) - 1) / Int64(width)) + 1
            peaks.append(contentsOf: repeatElement(WaveformPeak(), count: required - peaks.count))
            for channel in 0..<channels {
                let source = pcm.format.isInterleaved ? data[0] + channel + offset * stride : data[channel] + offset
                vDSP_biquad(filter, &delays[channel], source, stride, &bass, 1, vDSP_Length(count))
                bass.withUnsafeBufferPointer { bass in
                    var position = 0
                    while position < count {
                        let sourceFrame = Int(frames) + position
                        let length = min(count - position, width - sourceFrame % width)
                        let first = source + position * stride
                        var peak = WaveformPeak()
                        vDSP_minv(first, stride, &peak.low, vDSP_Length(length))
                        vDSP_maxv(first, stride, &peak.high, vDSP_Length(length))
                        vDSP_maxmgv(bass.baseAddress! + position, 1, &peak.bass, vDSP_Length(length))
                        peaks[sourceFrame / width].include(peak)
                        position += length
                    }
                }
            }
            frames += Int64(count)
        }
        guard frames > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return Self(sampleRate: rate, frames: frames, framesPerPeak: width, peaks: peaks)
    }
}

extension SourceWaveform {
    // NUW v1, little endian: tag, UInt32 bucket width, Int64 frame count, Float64 rate,
    // one binary16 (low, high, bass) triple per bucket, then SHA-256 of header and peaks.
    private static let overviewTag = Data([0x4e, 0x55, 0x57, 1])
    private static let headerBytes = 24
    private static let peakBytes = 6
    private static let overviewLimit = 4096

    /// The offline batch covers the whole source region. Detail views still use read(url:start:end:).
    public static func batchOverview(url: URL, start: Double? = nil, end: Double? = nil, data: Data? = nil) throws -> Data {
        let wave = try read(url: url, start: start, end: end, data: data, peakLimit: overviewLimit)
        return try encodeOverview(wave)
    }

    enum SharedPCMError: Error { case inconsistentLength }

    /// Only whole tracks can share these buffers. The waveform reads to EOF while tempo uses
    /// the reported duration, so retry independently if the two frame counts disagree.
    static func sharedOverview(url: URL, data: Data?, receive: (AVAudioPCMBuffer) throws -> Void) throws -> Data {
        var expected: Int64 = 0
        let wave = try read(url: url, start: nil, end: nil, data: data, peakLimit: overviewLimit) { pcm, count, estimate in
            guard estimate > 0, Int(pcm.frameLength) == count else { throw SharedPCMError.inconsistentLength }
            expected = estimate
            try receive(pcm)
        }
        guard wave.frames == expected else { throw SharedPCMError.inconsistentLength }
        return try encodeOverview(wave)
    }

    private static func encodeOverview(_ wave: SourceWaveform) throws -> Data {
        guard let width = UInt32(exactly: wave.framesPerPeak), wave.peaks.allSatisfy({
            $0.low >= -65504 && $0.low <= $0.high && $0.high <= 65504 && (0...65504).contains($0.bass)
        }) else { throw CocoaError(.fileReadCorruptFile) }
        var blob = overviewTag
        withUnsafeBytes(of: width.littleEndian) { blob.append(contentsOf: $0) }
        withUnsafeBytes(of: wave.frames.littleEndian) { blob.append(contentsOf: $0) }
        withUnsafeBytes(of: wave.sampleRate.bitPattern.littleEndian) { blob.append(contentsOf: $0) }
        blob.count += wave.peaks.count * peakBytes
        let success = blob.withUnsafeMutableBytes { bytes in
            wave.peaks.withUnsafeBytes {
                convertPeaks(from: $0, to: UnsafeMutableRawBufferPointer(rebasing: bytes[headerBytes...]), encoding: true)
            }
        }
        guard success else { throw CocoaError(.fileReadUnknown) }
        blob.append(contentsOf: SHA256.hash(data: blob))
        return blob
    }

    public static func decodeOverview(_ data: Data) -> Self? {
        let overhead = headerBytes + SHA256.Digest.byteCount
        guard data.count >= overhead + peakBytes, data.count <= overhead + overviewLimit * peakBytes,
              data.starts(with: overviewTag) else { return nil }
        let body = data.dropLast(SHA256.Digest.byteCount)
        guard SHA256.hash(data: body).elementsEqual(data.suffix(SHA256.Digest.byteCount)) else { return nil }
        return body.withUnsafeBytes { bytes in
            let width = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            let frames = Int64(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: Int64.self))
            let rate = Double(bitPattern: UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 16, as: UInt64.self)))
            guard width > 0, frames > 0, rate >= 1, rate < 10_000_000 else { return nil }
            let count = Int((frames - 1) / Int64(width)) + 1
            guard count <= overviewLimit, body.count == headerBytes + count * peakBytes else { return nil }
            var peaks = [WaveformPeak](repeating: WaveformPeak(), count: count)
            let success = peaks.withUnsafeMutableBytes {
                convertPeaks(from: UnsafeRawBufferPointer(rebasing: bytes[headerBytes...]), to: $0, encoding: false)
            }
            guard success, peaks.allSatisfy({
                $0.low.isFinite && $0.high.isFinite && $0.low <= $0.high && $0.bass.isFinite && $0.bass >= 0
            }) else { return nil }
            return Self(sampleRate: rate, frames: frames, framesPerPeak: Int(width), peaks: peaks)
        }
    }

    // vImage supports binary16 on both Intel and Apple silicon. Convert all three
    // packed Float fields in one pass, retaining quiet transients below a 16-bit PCM step.
    private static func convertPeaks(from source: UnsafeRawBufferPointer, to destination: UnsafeMutableRawBufferPointer,
                                     encoding: Bool) -> Bool {
        let width = vImagePixelCount(source.count / (encoding ? 4 : 2))
        guard MemoryLayout<WaveformPeak>.stride == 12 else { return false }
        var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: source.baseAddress),
                                  height: 1, width: width, rowBytes: source.count)
        var output = vImage_Buffer(data: destination.baseAddress, height: 1, width: width, rowBytes: destination.count)
        let flags = vImage_Flags(kvImageDoNotTile)
        let result = encoding ? vImageConvert_PlanarFtoPlanar16F(&input, &output, flags)
                              : vImageConvert_Planar16FtoPlanarF(&input, &output, flags)
        return result == kvImageNoError
    }
}
