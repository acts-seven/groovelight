import AVFAudio
import Foundation
import Testing
@testable import LibraryKit

/// RVA2 (relative volume adjustment) frames: decoding and encoding, and the read/write round trip on a file.
struct RVA2Tests {
    @Test func frameRoundTripKeepsChannelsAndPeaks() throws {
        let frame = RVA2Frame(identification: "track", channels: [
            .init(type: 0, volumeAdjustment: -6.5),
            .init(type: 2, volumeAdjustment: 1.25, peak: 0.5),
        ])
        let decoded = try #require(RVA2Frame(data: frame.data))
        #expect(decoded.identification == "track")
        #expect(decoded.channels.count == 2)
        #expect(abs(decoded.channels[0].volumeAdjustment - -6.5) < 0.001)
        #expect(decoded.channels[0].peak == nil)
        #expect(abs(decoded.channels[1].volumeAdjustment - 1.25) < 0.001)
        #expect(abs((decoded.channels[1].peak ?? 0) - 0.5) < 0.01)
        // The master channel is the file's single gain.
        #expect(decoded.volumeAdjustment == decoded.channels[0].volumeAdjustment)
        // No identification: not a frame.
        #expect(RVA2Frame(data: Data([0, 0])) == nil)
    }

    @Test func readsRVA2AndWritesGainsBackToTheFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("groovelight-rva2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("rva2.aiff")
        try MalformedID3Tests.writeAIFF(to: url)
        let frame = RVA2Frame(identification: "track", channels: [.init(type: 0, volumeAdjustment: -6)])
        try MalformedID3Tests.appendID3Chunk(to: url, frames: [
            MalformedID3Tests.frame("TIT2", [0] + Array("RVA2 Test".utf8)), // 0: Latin-1 text encoding
            MalformedID3Tests.frame("RVA2", [UInt8](frame.data)),
        ])

        let read = try TagReader.read(url)
        #expect(read.title == "RVA2 Test")
        #expect(read.rva2Frames.count == 1)
        #expect(read.rva2Frames.first?.identification == "track")
        #expect(abs((read.rva2Frames.first?.volumeAdjustment ?? 0) - -6) < 0.01)
        #expect(abs((read.replayGainTrackGain ?? 0) - -6) < 0.01)

        // A normalization edit is written back, so it is still there when the file is read again.
        _ = try TagWriter.write(TrackMetadata(title: "RVA2 Test"), replayGainTrackGain: -6.5,
                                replayGainAlbumGain: -5.25, to: url)
        let after = try TagReader.read(url)
        #expect(abs((after.replayGainTrackGain ?? 0) - -6.5) < 0.01)
        #expect(abs((after.replayGainAlbumGain ?? 0) - -5.25) < 0.01)
        #expect(after.rva2Frames.contains { $0.identification == "track" })
        #expect(after.rva2Frames.contains { $0.identification == "album" })
    }
}
