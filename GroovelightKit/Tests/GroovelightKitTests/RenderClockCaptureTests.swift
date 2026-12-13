#if os(macOS)
import AVFAudio
import BeatKit
import Foundation
import SFBAudioEngine
import Testing
@testable import PlayerCore

/// Optional hardware integration run. Route both engines to the specified loopback output
/// without changing the Mac's default output. The caller records its input independently.
@MainActor
struct RenderClockCaptureTests {
    struct Manifest: Decodable {
        struct Item: Decodable {
            var file: String
            var bpm: Double
            var phase: Double
            var firstKick: Double
            var lastKick: Double?
            var locked: Bool?
            var confidence: Double?
            var downbeatConfidence: Double?
            var stability: String?
            var phraseStartBar: Int?
            var barsPerPhrase: Int?
            var openingVerifications: [OpeningVerification]?
        }
        var outputID: UInt32
        var outgoing: Item
        var incoming: Item
        var mixAfter: Double
        var seconds: Double
        var keyLock: Bool?
        var bassSwap: Bool?
        var startPosition: Double?
        var expectedLength: Double?
        var autoEnd: Bool?
        var tapDirectory: String?
        var expectAlignment: Bool?
    }

    /// Offline rendering supplies sample positions without a physical output clock.
    /// A scheduled source must keep the cue intact even when its host deadline is in the past.
    @Test func unclockedRenderingHoldsTheScheduledCue() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = try #require(PlaybackTests.tones(1, albums: ["Clock"], in: directory).first)
        let decoder = try PlaybackController.makeDecoder(for: item)
        try decoder.open()
        let player = AudioPlayer()
        defer { player.stop() }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        var offline: AVAudioEngine?
        var setupError: Error?
        player.modifyProcessingGraph { engine in
            engine.stop()
            do {
                try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
                offline = engine
            } catch { setupError = error }
        }
        if let setupError { throw setupError }
        let engine = try #require(offline)
        player.scheduledRenderHostTime = 1
        try player.play(decoder)
        for _ in 0..<50 where decoder.position < 2_048 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(decoder.position >= 2_048, "The decoder must have non-silent audio ready before the clock test.")
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        var silentFrames = 0
        for _ in 0..<12 {
            if try engine.renderOffline(512, to: buffer) == .success {
                let samples = try #require(buffer.floatChannelData?[0])
                #expect(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)).allSatisfy { $0 == 0 })
                silentFrames += Int(buffer.frameLength)
            }
        }
        #expect(silentFrames >= 2_048)
        #expect(player.scheduledRenderHostTime == 1)
        #expect(player.firstRenderedHostTime == 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["NU_MIX_CAPTURE"] != nil), .timeLimit(.minutes(3)))
    func renderSixteenBars() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["NU_MIX_CAPTURE"])
        let config = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let output = OutputDevice(id: config.outputID)
        try #require(output.name == "BlackHole 2ch", "A private loopback is required for this capture.")
        let player = PlaybackController()
        try player.routeOutput(to: output)
        player.volume = 0.8
        player.isAutomixing = true
        // Use the app's processing chain unless isolating a specific stage.
        if let enabled = config.bassSwap { player.bassSwapEnabled = enabled }
        if let enabled = config.keyLock { player.keyLockEnabled = enabled }
        let tracks = try [config.outgoing, config.incoming].enumerated().map { index, spec in
            let url = URL(fileURLWithPath: spec.file)
            let file = try AVAudioFile(forReading: url)
            return PlayableItem(id: Int64(index + 1), url: url, title: url.lastPathComponent,
                                artist: "Capture", album: "Deck \(index + 1)",
                                duration: Double(file.length) / file.fileFormat.sampleRate, albumKey: String(index),
                                bpm: spec.bpm, beatPhase: spec.phase, beatsPerBar: 4, barsPerPhrase: spec.barsPerPhrase ?? 1,
                                firstKick: spec.firstKick, lastKick: spec.lastKick, beatConfidence: spec.confidence,
                                downbeatConfidence: spec.downbeatConfidence, gridStability: spec.stability,
                                phraseStartBar: spec.phraseStartBar, gridLocked: spec.locked ?? true,
                                openingVerifications: spec.openingVerifications)
        }
        let captures = config.tapDirectory.map { _ in
            (0..<2).map { deck in
                let capture = PreFaderCapture()
                let node = player.preFaderOutput(deck: deck)
                node.installTap(onBus: 0, bufferSize: 1024, format: nil, block: capture.block)
                return capture
            }
        }
        let autoEnd = config.autoEnd == true
        player.play(tracks, position: config.startPosition)
        defer { player.stop() }
        if !autoEnd {
            try await Task.sleep(for: .seconds(config.mixAfter))
            player.next()
        }
        for _ in 0..<200 where !player.isMixing { try await Task.sleep(for: .milliseconds(50)) }
        let display = try #require(player.mixDisplay)
        print("Rendered transition from \(display.outgoingStart) to \(display.incomingStart), incoming/outgoing rate \(display.tempoRatio), length \(display.length)")
        if let error = display.renderStartError {
            print("Measured render launch error \(error * 1000) ms")
        }
        if config.expectAlignment ?? true {
            let error = try #require(display.renderStartError)
            #expect(abs(error) <= 0.001)
        }
        #expect(display.phaseAligned == (config.expectAlignment ?? true))
        print("Observed device-clock alignment: \(display.phaseAligned)")
        for deck in 0..<2 {
            if let engine = player.preFaderOutput(deck: deck).engine,
               let source = engine.attachedNodes.first(where: { $0 is AVAudioSourceNode }) {
                let fileRate = source.outputFormat(forBus: 0).sampleRate
                let outputRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
                print("Deck \(deck) source \(fileRate) Hz, output \(outputRate) Hz, downstream latency \(source.outputPresentationLatency) s")
            }
        }
        #expect(abs(display.length - (config.expectedLength ?? config.seconds)) < 0.05)
        try await Task.sleep(for: .seconds(display.length + 1))
        #expect(!player.isMixing)
        #expect(player.current?.id == 2)
        if let path = config.tapDirectory, let captures {
            let folder = URL(filePath: path, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (index, capture) in captures.enumerated() {
                player.preFaderOutput(deck: index).removeTap(onBus: 0)
                try capture.write(in: folder, name: index == 0 ? "outgoing" : "incoming")
            }
            try String(AVAudioTime.seconds(forHostTime: display.scheduledHostTime)).write(
                to: folder.appendingPathComponent("scheduled-seconds.txt"), atomically: true, encoding: .utf8)
        }
    }
}

/// The optional capture is upstream of the deck's output gain. Both renders use the same
/// device clock, so the muted first incoming beat and the last outgoing beat remain measurable.
private final class PreFaderCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var mono = Data()
    private var index: [(Int, Int, Double, Double)] = []

    var block: AVAudioNodeTapBlock {
        { [self] buffer, time in
            guard time.isHostTimeValid, let channels = buffer.floatChannelData else { return }
            let n = Int(buffer.frameLength)
            guard n > 0, buffer.format.channelCount > 0 else { return }
            let stereo = buffer.format.channelCount > 1
            var samples = Array(repeating: Float(0), count: n)
            for i in 0..<n {
                let offset = i * buffer.stride
                samples[i] = stereo ? 0.5 * (channels[0][offset] + channels[1][offset]) : channels[0][offset]
            }
            lock.withLock {
                index.append((mono.count / 4, n, buffer.format.sampleRate, AVAudioTime.seconds(forHostTime: time.hostTime)))
                samples.withUnsafeBytes { mono.append(contentsOf: $0) }
            }
        }
    }

    func write(in folder: URL, name: String) throws {
        let (audio, chunks) = lock.withLock { (mono, index) }
        try audio.write(to: folder.appendingPathComponent(name + ".f32"))
        let rows = chunks.map { "\($0.0),\($0.1),\($0.2),\($0.3)" }
        try (["frame,count,sample_rate,host_seconds"] + rows).joined(separator: "\n")
            .write(to: folder.appendingPathComponent(name + ".csv"), atomically: true, encoding: .utf8)
    }
}
#endif
