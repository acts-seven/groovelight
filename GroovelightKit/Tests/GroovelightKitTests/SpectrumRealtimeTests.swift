import AVFAudio
import Testing
@testable import PlayerCore

/// The analyzer's buffers are reused on the audio thread, so what it hands out must be copies.
struct SpectrumRealtimeTests {
    @Test func latestFrameIsACopyOfTheAnalyzerState() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        buffer.frameLength = 1024
        for channel in 0..<2 {
            for i in 0..<1024 {
                buffer.floatChannelData![channel][i] = 0.5 * sin(2 * .pi * 440 * Float(i) / 44_100)
            }
        }
        let analyzer = SpectrumAnalyzer()
        analyzer.process(buffer)
        var frame = analyzer.latestFrame
        #expect(frame.bands.contains { $0 > 0 })
        frame.bands[0] = 42
        frame.waveform[0] = 42
        // Mutating a returned frame must not touch the analyzer's (reused) buffers.
        #expect(analyzer.latestFrame.bands[0] != 42)
        #expect(analyzer.latestFrame.waveform[0] != 42)
    }

    @Test func processKeepsWorkingOnTheSameBuffers() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        buffer.frameLength = 1024
        for channel in 0..<2 {
            for i in 0..<1024 {
                buffer.floatChannelData![channel][i] = 0.5 * sin(2 * .pi * 1_000 * Float(i) / 44_100)
            }
        }
        let analyzer = SpectrumAnalyzer()
        var levels: [Float] = []
        for _ in 0..<3 {
            analyzer.process(buffer)
            levels.append(analyzer.latestFrame.level)
        }
        // The same input gives the same loudness every callback (no stale scratch leaking in).
        #expect(levels.allSatisfy { abs($0 - levels[0]) < 1e-4 })
        analyzer.reset()
        #expect(analyzer.latestFrame.level == 0)
        #expect(analyzer.latestFrame.bands.allSatisfy { $0 == 0 })
    }

    @Test func downsampleReusesTheDestination() {
        var out = [Float](repeating: 0, count: 4)
        SpectrumAnalyzer.downsample([0, 1, 2, 3, 4, 5, 6, 7], into: &out)
        #expect(out == [0, 2, 4, 6])
        // A short input is padded with zeros, and old values never survive.
        SpectrumAnalyzer.downsample([1, 2], into: &out)
        #expect(out == [1, 2, 0, 0])
    }
}
