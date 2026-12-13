import AVFAudio
import Foundation
import Testing
@testable import LibraryKit

struct SourceWaveformTests {
    private let rate = 48_000.0

    private func write(_ url: URL, frames: Int, rightGain: Float = -1, samples: (Int) -> Float) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let data = try #require(buffer.floatChannelData)
        for i in 0..<frames {
            data[0][i] = samples(i)
            data[1][i] = rightGain * data[0][i]
        }
        try file.write(from: buffer)
    }

    @Test func cueRegionAndLastPartialBucketPreserveOppositePolarityPeaks() throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try write(url, frames: 52_000) { [0, 48_000, 48_300, 48_301].contains($0) ? Float($0 == 48_301 ? 1.0 : 0.7) : 0 }
        let wave = try SourceWaveform.read(url: url, start: 1, end: 48_301 / rate)
        #expect(wave.frames == 301)
        let columns = wave.columns(in: 0..<wave.duration, count: 4)
        #expect(abs(columns[0].high - 0.7) < 0.001)
        #expect(abs(columns[0].low + 0.7) < 0.001)
        #expect(abs(columns[3].high - 0.7) < 0.001)
        #expect(wave.columns(in: 0..<wave.duration, count: 1).first?.high == columns[0].high)
    }

    @Test func wholeSongIncludesQuietIntroLoudMiddleAndVeryLastFrame() throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let frames = 48_000 * 63 + 17
        try write(url, frames: frames) { i in
            if i == 0 { return 0.0003 }
            if i == frames / 2 { return 0.97 }
            if i == frames - 1 { return 0.0007 }
            return 0
        }
        let wave = try SourceWaveform.read(url: url)
        #expect(wave.frames == Int64(frames))
        for width in [25, 1251, 4095] {
            let columns = wave.columns(in: 0..<wave.duration, count: width)
            #expect(columns.count == width)
            #expect(abs(columns[0].high - 0.0003) < 0.00001)
            #expect(columns[width / 4].high == 0)
            #expect(columns[width / 2].high > 0.96)
            #expect(abs(columns[width - 1].low + 0.0007) < 0.00001)
        }
    }

    @Test func tinyTrackKeepsSilenceBetweenItsFirstAndLastSamples() throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try write(url, frames: 64) { $0 == 0 ? 0.1 : ($0 == 63 ? 0.9 : 0) }
        let wave = try SourceWaveform.read(url: url)
        let columns = wave.columns(in: 0..<wave.duration, count: 128)
        #expect(columns[0].high > 0.09 && columns[0].high < 0.11)
        #expect(columns[64].high == 0)
        #expect(columns[127].high > 0.89)
    }

    @Test func batchOverviewUsesSuppliedAudioAndPreservesQuietStereoEdges() throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let frames = 48_000 * 10 + 17
        try write(url, frames: frames) { i in
            if i == 0 { return 0.000003 }
            if i == frames - 1 { return 0.000007 }
            return (frames / 2..<frames / 2 + 2_000).contains(i) ? 0.8 : 0
        }
        let source = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        let blob = try SourceWaveform.batchOverview(url: url, data: source)
        #expect(blob.count <= 32 * 1024)
        let wave = try #require(SourceWaveform.decodeOverview(blob))
        #expect(wave.sampleRate == rate)
        #expect(wave.frames == Int64(frames))
        #expect((4000...4096).contains(wave.peaks.count))
        let columns = wave.columns(in: 0..<wave.duration, count: 1001)
        #expect(abs(columns[0].high - 0.000003) < 0.0000001)
        #expect(columns[250].high == 0)
        #expect(abs(columns[500].high - 0.8) < 0.001)
        #expect(abs(columns[500].low + 0.8) < 0.001)
        #expect(columns[502].bass > 0.7)
        let batch = try TempoAnalyzer.analyzeForBatch(url: url, start: nil, end: nil, data: source)
        #expect(batch.overview == blob)
        #expect(batch.analysis.windows == nil)
        #expect(abs(columns[1000].low + 0.000007) < 0.0000001)
    }

    @Test func sharedDecodePreservesMonoTimingAndStereoOverviewAcrossWindowBoundary() throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let frames = 48_000 * 31 + 17
        try write(url, frames: frames, rightGain: 0.5) { i in
            if i == frames - 1 { return -0.9 }
            let offset = i % 24_000
            if offset == 0 { return 0.98 }
            guard offset < 6_000 else { return 0 }
            let seconds = Double(offset) / rate
            return Float(sin(2 * .pi * 75 * seconds) * exp(-35 * seconds))
        }
        var reference = try TempoAnalyzer.analyzeDetailed(url: url)
        #expect(reference.windows?.count == 2)
        reference.windows = nil
        let peaks = try SourceWaveform.batchOverview(url: url)
        let batch = try TempoAnalyzer.analyzeForBatch(url: url, start: nil, end: nil, data: nil)
        #expect(batch.analysis == reference)
        #expect(batch.overview == peaks)
    }

    @Test func batchOverviewExcludesAdjacentCueTracksAndRejectsDamage() throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try write(url, frames: 100_000) { i in
            if i < 48_000 || i >= 96_001 { return 1 }
            return i == 96_000 ? 0.6 : 0
        }
        let blob = try SourceWaveform.batchOverview(url: url, start: 1, end: 96_001 / rate)
        let batch = try TempoAnalyzer.analyzeForBatch(url: url, start: 1, end: 96_001 / rate, data: nil)
        #expect(batch.overview == blob)
        #expect(try batch.analysis == TempoAnalyzer.analyzeDetailed(url: url, start: 1, end: 96_001 / rate, includeWindows: false))
        let wave = try #require(SourceWaveform.decodeOverview(blob))
        #expect(wave.frames == 48_001)
        #expect(wave.peaks.first?.low == 0)
        let last = try #require(wave.peaks.last)
        #expect(abs(last.high - 0.6) < 0.001)
        #expect(SourceWaveform.decodeOverview(Data()) == nil)
        #expect(SourceWaveform.decodeOverview(blob.dropLast()) == nil)
        #expect(SourceWaveform.decodeOverview(blob + Data(count: 32 * 1024)) == nil)
        for index in [3, 4, 24, blob.endIndex - 1] {
            var damaged = blob
            damaged[index] ^= 1
            #expect(SourceWaveform.decodeOverview(damaged) == nil)
        }
    }

    @Test func bassLayerFollowsTheLowBandAndPreservesTimeAcrossDecodeChunks() throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try write(url, frames: 96_000) { i in
            let hz = i < 48_000 ? 60.0 : 4000
            return Float(sin(2 * .pi * hz * Double(i) / rate)) * 0.8
        }
        let wave = try SourceWaveform.read(url: url)
        let low = try #require(wave.columns(in: 0.25..<0.75, count: 1).first)
        let high = try #require(wave.columns(in: 1.25..<1.75, count: 1).first)
        #expect(low.bass > 0.7)
        #expect(high.bass < 0.02)
        #expect(high.high > 0.7)
    }

    @Test func cacheSeparatesRegionsAndFileRevisionsAndRestoresAfterCorruption() async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "test.wav")
        let cacheDir = dir.appending(path: "cache")
        try write(url, frames: 96_000) { $0 < 48_000 ? 0.1 : 0.5 }
        let cache = WaveformCache(directory: cacheDir)
        _ = try await cache.load(url: url, start: 0, end: 1)
        let second = try await cache.load(url: url, start: 1, end: 2)
        #expect(second.peaks[0].high > 0.49)
        let files = try FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)
        #expect(files.count == 2)
        let restored = try await WaveformCache(directory: cacheDir).load(url: url, start: 0, end: 1)
        #expect(abs(restored.peaks[0].high - 0.1) < 0.001)
        for file in files { try Data("incomplete".utf8).write(to: file) }
        let recovered = try await WaveformCache(directory: cacheDir).load(url: url, start: 0, end: 1)
        #expect(recovered.frames == 48_000)
        try write(url, frames: 120_000) { _ in 0.9 }
        let replaced = try await cache.load(url: url, start: 1, end: 2)
        #expect(replaced.peaks[0].high > 0.89)
    }

    @Test func cacheEvictsOldEntriesWithinItsByteBudget() async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "regions.wav")
        try write(url, frames: 144_000) { _ in 0.5 }
        let cached = dir.appending(path: "cache")
        let cache = WaveformCache(directory: cached, byteLimit: 10_000)
        for offset in 0..<3 {
            let wave = try await cache.load(url: url, start: Double(offset), end: Double(offset + 1))
            #expect(wave.frames == 48_000)
        }
        let files = try FileManager.default.contentsOfDirectory(at: cached, includingPropertiesForKeys: [.fileSizeKey])
        #expect(files.count == 1)
        let size = try #require(files.first?.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(size <= 10_000)
    }
}
