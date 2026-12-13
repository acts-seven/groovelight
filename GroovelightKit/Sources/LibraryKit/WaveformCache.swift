import CryptoKit
import Foundation

/// Serializes disk reads and decoding. Only explicitly opened tracks enter the cache.
public actor WaveformCache {
    public static let shared = WaveformCache()
    private let directory: URL
    private let byteLimit: Int
    private var last: (key: String, value: SourceWaveform)?

    init(directory: URL? = nil, byteLimit: Int = 128 * 1024 * 1024) {
        self.directory = directory ?? URL.cachesDirectory.appending(path: "Groovelight/Waveform-v1", directoryHint: .isDirectory)
        self.byteLimit = byteLimit
    }

    private struct Key: Encodable {
        let version = 2 // Adaptive peak resolution for short clips.
        var path: String
        var bytes: Int64
        var fileID: UInt64?
        var modified: Date
        var start: Double?
        var end: Double?
    }

    public func load(url: URL, start: Double?, end: Double?) throws -> SourceWaveform {
        try Task.checkCancellation()
        // URL resource values can outlive a file replacement when the caller reuses a URL.
        let file = try FileManager.default.attributesOfItem(atPath: url.path)
        // Without a media revision there is no safe persistent key.
        guard let bytes = (file[.size] as? NSNumber)?.int64Value, let modified = file[.modificationDate] as? Date else {
            return try SourceWaveform.read(url: url, start: start, end: end)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let key = Key(path: url.standardizedFileURL.path, bytes: bytes, fileID: (file[.systemFileNumber] as? NSNumber)?.uint64Value,
                      modified: modified, start: start, end: end)
        let digest = SHA256.hash(data: try encoder.encode(key)).map { String(format: "%02x", $0) }.joined()
        if let last, last.key == digest { return last.value }
        let entry = directory.appending(path: digest + ".peaks")
        if let data = try? Data(contentsOf: entry, options: .mappedIfSafe), let wave = try? Stored(data: data).waveform() {
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: entry.path)
            last = (digest, wave)
            return wave
        }
        let wave = try SourceWaveform.read(url: url, start: start, end: end)
        try Task.checkCancellation()
        last = (digest, wave)
        if let data = try? Stored(wave).encoded(), data.count <= byteLimit {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: entry, options: .atomic)
                try trim()
            } catch {
                // Cache I/O is optional. The freshly decoded waveform is already available.
            }
        }
        return wave
    }

    private func trim() throws {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
        let files = try urls.filter { $0.pathExtension == "peaks" }.map { url in
            let info = try url.resourceValues(forKeys: Set(keys))
            return (url: url, date: info.contentModificationDate ?? .distantPast, bytes: info.fileSize ?? 0)
        }
        var total = files.reduce(0) { $0 + $1.bytes }
        for file in files.sorted(by: { $0.date < $1.date }) {
            if total <= byteLimit { break }
            try FileManager.default.removeItem(at: file.url)
            total -= file.bytes
        }
    }

    private struct Stored: Codable {
        let rate: Double
        let frames: Int64
        let width: Int
        let samples: Data

        init(_ wave: SourceWaveform) {
            rate = wave.sampleRate
            frames = wave.frames
            width = wave.framesPerPeak
            samples = wave.peaks.withUnsafeBytes { Data($0) }
        }

        init(data: Data) throws {
            guard data.count < 4 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
            self = try PropertyListDecoder().decode(Self.self, from: data)
        }

        func encoded() throws -> Data {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            return try encoder.encode(self)
        }

        func waveform() throws -> SourceWaveform {
            guard rate.isFinite, rate > 0, frames > 0, width > 0 else { throw CocoaError(.fileReadCorruptFile) }
            let count = (frames - 1) / Int64(width) + 1
            guard count <= SourceWaveform.maxPeaks, samples.count == count * Int64(MemoryLayout<WaveformPeak>.stride)
            else { throw CocoaError(.fileReadCorruptFile) }
            var peaks = [WaveformPeak](repeating: WaveformPeak(), count: Int(count))
            _ = peaks.withUnsafeMutableBytes { samples.copyBytes(to: $0) }
            guard peaks.allSatisfy({ $0.low.isFinite && $0.high.isFinite && $0.low <= $0.high && $0.bass.isFinite && $0.bass >= 0 })
            else { throw CocoaError(.fileReadCorruptFile) }
            return SourceWaveform(sampleRate: rate, frames: frames, framesPerPeak: width, peaks: peaks)
        }
    }
}
