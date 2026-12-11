import AVFAudio
import Foundation
import Testing
@testable import LibraryKit

/// Files tagged by some DJ tools contain ID3v2 frames that used to abort the process
/// (libc++ hardens `std::list::front()` on an empty list) instead of merely being ignored.
struct MalformedID3Tests {
    /// A short AIFF file followed by an ID3v2.3 chunk holding a title and a channel-less RVA2 frame.
    @Test func readsAIFFWithChannelLessRVA2Frame() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("groovelight-id3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("channel-less-rva2.aiff")
        try Self.writeAIFF(to: url)
        try Self.appendID3Chunk(to: url, frames: [
            Self.frame("TIT2", [0] + Array("Crash Test".utf8)), // 0: Latin-1 text encoding
            // Identification only ("track" + terminator): the channel list parsed from this frame is empty.
            Self.frame("RVA2", Array("track".utf8) + [0]),
        ])

        let tags = try TagReader.read(url)
        #expect(tags.title == "Crash Test")
        #expect(tags.replayGainTrackGain == nil)
        #expect(tags.duration > 0)
    }

    // MARK: - File generation

    static func writeAIFF(to url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_410)!
        buffer.frameLength = 4_410
        for channel in 0..<2 {
            for frame in 0..<4_410 {
                buffer.floatChannelData![channel][frame] = 0.1 * sin(2 * .pi * 220 * Float(frame) / 44_100)
            }
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
        ]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            try file.write(from: buffer)
        }
    }

    /// An ID3v2.3 frame: identifier, big-endian size, flags, payload.
    static func frame(_ identifier: String, _ payload: [UInt8]) -> [UInt8] {
        var bytes = Array(identifier.utf8)
        let size = UInt32(payload.count)
        bytes += [UInt8(size >> 24 & 0xFF), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)]
        bytes += [0, 0]
        return bytes + payload
    }

    /// Appends an `ID3 ` chunk to an AIFF (IFF) file and fixes the FORM size.
    static func appendID3Chunk(to url: URL, frames frameList: [[UInt8]]) throws {
        let frames = frameList.flatMap { $0 }
        var tag = Array("ID3".utf8)
        tag += [3, 0, 0]                        // v2.3, no flags
        let tagSize = frames.count + frames.count % 2 // one pad byte keeps the chunk even
        tag += [UInt8(tagSize >> 21 & 0x7F), UInt8(tagSize >> 14 & 0x7F),
                UInt8(tagSize >> 7 & 0x7F), UInt8(tagSize & 0x7F)]
        tag += frames
        if frames.count % 2 == 1 { tag.append(0) }

        var chunk = Array("ID3 ".utf8)
        let size = UInt32(tag.count)
        chunk += [UInt8(size >> 24 & 0xFF), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)]
        chunk += tag

        var data = try Data(contentsOf: url)
        data.append(contentsOf: chunk)
        let formSize = UInt32(data.count - 8)
        data.replaceSubrange(4..<8, with: [UInt8(formSize >> 24 & 0xFF), UInt8(formSize >> 16 & 0xFF),
                                           UInt8(formSize >> 8 & 0xFF), UInt8(formSize & 0xFF)])
        try data.write(to: url)
    }
}
