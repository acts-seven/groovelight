import AVFAudio
@testable import BeatKit
import Foundation
import Testing
@testable import LibraryKit
@testable import PlayerCore

/// Plays real files through the full engine graph (EQ + analyzer tap) to catch threading and graph problems.
/// One at a time: they share the real output device, and the bit-perfect test switches its sample rate.
@MainActor
@Suite(.serialized)
struct PlaybackTests {
    @Test func launchRestoreOrdersCommandsAndHonoursNewSelections() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(1, albums: ["A", "B", "C"], in: directory)
        var saved = PlayQueue()
        saved.set([items[0]])
        var attempts = 0
        let controller = PlaybackController(startAudio: { _, _ in
            attempts += 1
            throw NSError(domain: "test", code: 1)
        })
        controller.beginQueueRestore()
        controller.playLater([items[2]])
        controller.playNext([items[1]])
        controller.repeatMode = .all
        controller.seek(to: 0.4)
        #expect(controller.current == nil && attempts == 0)
        controller.finishQueueRestore(saved, position: 0.2)
        #expect(controller.queue.items == items)
        #expect(controller.repeatMode == .all && controller.currentTime == 0.4 && attempts == 0)

        let replacement = PlaybackController(startAudio: { _, _ in
            attempts += 1
            throw NSError(domain: "test", code: 1)
        })
        replacement.beginQueueRestore()
        replacement.togglePlayPause()
        replacement.play([items[2]], position: 0.25)
        replacement.finishQueueRestore(saved, position: 0.2)
        #expect(replacement.queue.items == [items[2]] && replacement.currentTime == 0.25)
        #expect(attempts == 1)
    }

    @Test func deviceChangesDrainBeforeTheLatestStart() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(1, albums: ["A", "B"], in: directory)
        var steps: [Int] = []
        let controller = PlaybackController(startAudio: { _, _ in
            steps.append(3)
            throw NSError(domain: "test", code: 1)
        })
        controller.scheduleDeviceChange { await Task.yield(); steps.append(1); return true }
        controller.play(items)
        let last = controller.scheduleDeviceChange { steps.append(2); return true }
        controller.play(items, startAt: 1, position: 0.25)
        controller.engineStateChanged(deck: controller.deck, .playing)
        #expect(controller.state == .stopped)
        #expect(steps.isEmpty)
        _ = await last.value
        for _ in 0..<100 where steps.count < 3 { await Task.yield() }
        #expect(steps == [1, 2, 3])
        #expect(controller.queue.currentIndex == 1 && controller.currentTime == 0.25)
    }

    @Test func stoppedBackendErrorKeepsPositionAndReportsOnce() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(1, albums: ["A"], in: directory)
        let controller = PlaybackController(startAudio: { _, _ in })
        var failures = 0
        controller.onOutputFailed = { _ in failures += 1 }
        controller.play(items, position: 0.25)
        #expect(controller.state == .playing)
        for _ in 0..<2 { controller.engineError(deck: controller.deck, NSError(domain: "test", code: 1)) }
        #expect(controller.state == .stopped && failures == 1)
        #expect(controller.queue.currentIndex == 0 && controller.currentTime == 0.25)
    }

    @Test func failingOutputDoesNotSkipOrRescanTheLibrary() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(1, albums: ["A", "B"], in: directory)
        var attempts = 0
        let controller = PlaybackController(startAudio: { _, _ in
            attempts += 1
            throw NSError(domain: "com.apple.coreaudio.avfaudio", code: 2_003_329_396)
        })
        var badFiles = 0, reports = 0
        controller.onItemFailed = { _ in badFiles += 1 }
        controller.onOutputFailed = { _ in reports += 1 }
        controller.play(items, position: 0.375)
        #expect(controller.state == .stopped)
        #expect(controller.queue.currentIndex == 0)
        #expect(controller.currentTime == 0.375)
        #expect(attempts == 1 && badFiles == 0 && reports == 1)
        controller.togglePlayPause()
        #expect(attempts == 2 && badFiles == 0 && reports == 2)
        #expect(controller.queue.currentIndex == 0 && controller.currentTime == 0.375)
    }

    @Test func missingFilesAreBoundedAndDoNotTransferASeek() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(0.5, albums: ["A", "B"], in: directory)
        try FileManager.default.removeItem(at: items[0].url)
        let controller = PlaybackController(startAudio: { _, _ in throw CocoaError(.fileWriteUnknown) })
        var failed: [Int64] = []
        controller.onItemFailed = { failed.append($0.id) }
        controller.play(items, position: 0.25)
        #expect(failed == [items[0].id])
        #expect(controller.queue.currentIndex == 1 && controller.currentTime == 0)
        try FileManager.default.removeItem(at: items[1].url)
        failed = []
        controller.repeatMode = .all
        controller.play(Array(repeating: items, count: 500).flatMap { $0 })
        #expect(controller.state == .stopped)
        #expect(failed.count == 3)
        #expect(controller.lastError != nil)
    }

    @Test(.timeLimit(.minutes(1))) func playsAndAdvancesGaplessly() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-play-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try ScannerIntegrationTests.makeFixtures(in: directory).filter { $0.pathExtension != "wav" }.prefix(2)
        let items = files.enumerated().map { index, url in
            PlayableItem(id: Int64(index), url: url, title: url.lastPathComponent, artist: "A", album: "B", duration: 1)
        }
        let player = PlaybackController()
        player.volume = 0
        player.equalizerEnabled = true
        player.equalizerPreset = EQPreset.builtIns[1]
        var started: [Int64] = []
        player.onItemStarted = { started.append($0.id) }

        player.play(items)
        #expect(player.state == .playing)

        // Each fixture is 1 s long: within ~3 s both should have played and the queue should end.
        for _ in 0..<40 where player.state != .stopped {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(started == [0, 1])
        #expect(player.state == .stopped)
        #expect(player.lastError == nil)
        // The analyzer saw real audio.
        #expect(player.analyzer.latestFrame.bands.contains { $0 > 0 } || player.analyzer.latestFrame.level == 0)
    }

    /// Tone files of `seconds` each (WAV), as playable items of the given albums.
    static func tones(_ seconds: Double, albums: [String], in directory: URL) throws -> [PlayableItem] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        return try albums.enumerated().map { index, album in
            let url = directory.appendingPathComponent("tone\(index).wav")
            let frames = AVAudioFrameCount(44_100 * seconds)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            for channel in 0..<2 {
                for i in 0..<Int(frames) { buffer.floatChannelData![channel][i] = 0.2 * sin(2 * .pi * Float(330 + index * 110) * Float(i) / 44_100) }
            }
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
                                           AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
            let file = try AVAudioFile(forWriting: url, settings: settings)
            try file.write(from: buffer)
            return PlayableItem(id: Int64(index), url: url, title: "Tone \(index)", artist: "A", album: album, duration: seconds,
                                albumKey: album, trackGain: -6)
        }
    }

    /// A valid WAV with no audio frames: the decoder opens, reports a format, and renders nothing.
    static func emptyWAV(in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("empty-\(UUID().uuidString).wav")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100,
                                       AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false]
        _ = try AVAudioFile(forWriting: url, settings: settings)
        return url
    }

    /// The same songs with a measured beat grid, so mixes are planned on phrases.
    static func gridded(_ items: [PlayableItem], bpm: Double, barsPerPhrase: Int) -> [PlayableItem] {
        items.map { item in
            PlayableItem(id: item.id, url: item.url, title: item.title, artist: item.artist, album: item.album,
                         duration: item.duration, albumKey: item.albumKey, trackGain: item.trackGain,
                         bpm: bpm, beatPhase: 0, beatsPerBar: 4, barsPerPhrase: barsPerPhrase, gridLocked: true)
        }
    }

    @Test func firstSixteenBarsMustBeVerifiedAtTheActualSelectedCue() throws {
        var item = PlayableItem(id: 1, url: URL(fileURLWithPath: "/unused"), title: "Pickup", artist: "", album: "",
                                duration: 100, bpm: 120, beatPhase: 0, firstKick: 0.5, beatConfidence: 1,
                                downbeatConfidence: 1, gridStability: "stable", phraseStartBar: 0)
        let grid = try #require(item.measuredGrid)
        let points = (0..<200).map { (beat: $0, residual: 0.0) }
        let trend = TimingTrend.measure(points, first: 0, last: 199, period: 0.5, beatsPerBar: 4, sampleRate: 48_000, detectedEndpoints: (0, 0))
        func evidence(at cue: Double, trackTrend: TimingTrend? = nil) -> OpeningVerification {
            let onsets = (0..<64).map { cue + 0.5 * Double($0) }
            var proof = OpeningVerification.measure(grid: grid, cue: cue, duration: item.duration, onsets: onsets,
                                                    trackTrend: trackTrend ?? trend, sampleRate: 48_000)
            let all = points.map { grid.beatTime($0.beat) }
            proof.trackBeatEvidence = TrackBeatEvidence(grid: grid, onsets: all, observedKicks: all, sampleRate: 48_000)
            return proof
        }

        #expect(item.verifiedOpening(cueAtFirstKick: true, preferPhrase: true) == nil)
        #expect(!item.verifiesTrackTiming)
        let shifted = points.map { (beat: $0.beat, residual: 0.070) }
        let offsetTrend = TimingTrend.measure(shifted, first: 0, last: 199, period: 0.5, beatsPerBar: 4, sampleRate: 48_000, detectedEndpoints: (0.070, 0.070))
        item.openingVerifications = [evidence(at: 2, trackTrend: offsetTrend)]
        #expect(!item.verifiesTrackTiming)
        let bar = evidence(at: 2)
        #expect(bar.isVerified)
        item.openingVerifications = [bar]
        #expect(item.verifiesTrackTiming)
        let barFallback = try #require(item.verifiedOpening(cueAtFirstKick: true, preferPhrase: true))
        #expect(!barFallback.phrase && barFallback.cue == 2)
        #expect(item.verifiesDeparture(at: 40, length: 32, into: barFallback, outgoingRate: 1, incomingRate: 1))
        let displaced = points.map { grid.beatTime($0.beat) + ((80..<144).contains($0.beat) ? 0.070 : 0) }
        var displacedProof = bar
        displacedProof.trackBeatEvidence = TrackBeatEvidence(grid: grid, onsets: displaced, observedKicks: displaced, sampleRate: 48_000)
        item.openingVerifications = [displacedProof]
        #expect(!item.verifiesDeparture(at: 40, length: 32, into: barFallback, outgoingRate: 1, incomingRate: 1))
        let shiftedFourMS = points.map { grid.beatTime($0.beat) + 0.004 }
        var steadyOffset = bar
        steadyOffset.trackBeatEvidence = TrackBeatEvidence(grid: grid, onsets: shiftedFourMS, observedKicks: shiftedFourMS, sampleRate: 48_000)
        item.openingVerifications = [steadyOffset]
        #expect(!item.verifiesDeparture(at: 40, length: 32, into: barFallback, outgoingRate: 1, incomingRate: 1))
        let increasing = points.map { grid.beatTime($0.beat) + Double(min(63, max(0, $0.beat - 80))) * 0.00075 / 63 }
        var driftingPair = bar
        driftingPair.trackBeatEvidence = TrackBeatEvidence(grid: grid, onsets: increasing, observedKicks: increasing, sampleRate: 48_000)
        item.openingVerifications = [driftingPair]
        // A 0.4 ms rate error and 0.75 ms of source drift exceed the shared 1 ms budget.
        let slower = 1 + 0.0004 / (63 * grid.secondsPerBeat)
        #expect(!item.verifiesDeparture(at: 40, length: 32, into: barFallback, outgoingRate: 1, incomingRate: slower))
        #expect(item.verifiesDeparture(at: 40, length: 32, into: barFallback, outgoingRate: 1, incomingRate: 1))
        let decreasing = points.map { grid.beatTime($0.beat) - Double(min(63, max(0, $0.beat - 4))) * 0.00075 / 63 }
        var opposite = barFallback
        opposite.evidence?.trackBeatEvidence = TrackBeatEvidence(grid: grid, onsets: decreasing, observedKicks: decreasing, sampleRate: 48_000)
        #expect(!item.verifiesDeparture(at: 40, length: 32, into: opposite, outgoingRate: 1, incomingRate: 1))

        item.openingVerifications = [bar]
        var next = item
        next.id = 2
        var queue = PlayQueue()
        queue.set([item, next])
        let player = PlaybackController()
        player.isAutomixing = true
        player.beatmatchEnabled = true
        player.crossfadeDuration = 16
        player.mixPhraseBars = 8
        player.restore(queue.snapshot, items: [1: item, 2: next])
        let eightBars = try #require(player.plannedTransition(at: 0))
        #expect(eightBars.phaseAligned && eightBars.length == 16)
        #expect(item.verifiedOpening(cueAtFirstKick: false, preferPhrase: true) == nil)
        item.openingVerifications = [bar, evidence(at: 16)]
        let phrase = try #require(item.verifiedOpening(cueAtFirstKick: true, preferPhrase: true))
        #expect(phrase.phrase && phrase.cue == 16 && phrase.durationLimit == 32)
        item.bpm = 120.1
        #expect(!item.verifiesTrackTiming)
        #expect(item.verifiedOpening(cueAtFirstKick: true, preferPhrase: true) == nil)
        item.gridLocked = true
        #expect(item.verifiedOpening(cueAtFirstKick: true, preferPhrase: true) != nil)
    }

    /// Plays `items` and returns when each started (seconds from the start) and when playback stopped.
    static func timeline(_ player: PlaybackController, _ items: [PlayableItem], limit: Double = 15) async throws -> (starts: [Int64: Double], end: Double?) {
        let clock = ContinuousClock()
        let start = clock.now
        var starts: [Int64: Double] = [:]
        func elapsed() -> Double { let d = clock.now - start; return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }
        player.onItemStarted = { starts[$0.id] = elapsed() }
        player.play(items)
        while player.state != .stopped, elapsed() < limit {
            try await Task.sleep(for: .milliseconds(50))
        }
        return (starts, player.state == .stopped ? elapsed() : nil)
    }

    @Test(.timeLimit(.minutes(1))) func crossfadesBetweenSongs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-fade-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(3, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.crossfadeDuration = 1
        player.normalization = .track
        var finished: [Int64] = []
        player.onItemFinished = { item, _ in finished.append(item.id) }
        let run = try await Self.timeline(player, items)
        // The second song starts about 1 s before the first ends, and everything ends about 1 s early.
        let second = try #require(run.starts[1])
        #expect(second > 1.6 && second < 2.6, "second song started at \(second) s")
        let end = try #require(run.end)
        #expect(end > 4.5 && end < 5.6, "stopped at \(end) s")
        #expect(finished == [0, 1])
        #expect(player.lastError == nil)
    }

    @Test(.timeLimit(.minutes(1))) func decksFeedTheWaveforms() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-levels-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(3, albums: ["X"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.play(items)
        try await Task.sleep(for: .seconds(1))
        let levels = player.recentLevels(deck: player.activeDeckIndex)
        #expect(!levels.isEmpty, "the deck playing should report levels for its waveform")
        #expect(levels.allSatisfy { $0 >= 0 && $0.isFinite })
        player.stop()
        #expect(player.recentLevels(deck: 0).isEmpty && player.recentLevels(deck: 1).isEmpty)
    }

    @Test func levelTapKeepsTheLatestHistory() {
        let tap = LevelTap()
        for i in 0..<100 { tap.push(Float(i), seconds: 0.02) }
        let values = tap.snapshot()
        #expect(values.count == 64)
        #expect(values.first?.level == 36)
        #expect(values.last?.level == 99)
        #expect(abs(values.reduce(0) { $0 + $1.seconds } - 1.28) < 1e-5)
        tap.reset()
        #expect(tap.snapshot().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func nextWaitsForThePhraseBoundaryInsteadOfCuttingIn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-phrase-next-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // 120 BPM with one-bar phrases: a boundary every 2 s.
        var items = Self.gridded(try Self.tones(8, albums: ["X", "Y"], in: directory), bpm: 120, barsPerPhrase: 1)
        items[1].gridStability = "drifting" // The operator corrected and locked this grid.
        let player = PlaybackController()
        player.volume = 0
        player.beatmatchEnabled = true
        player.isAutomixing = true
        player.crossfadeDuration = 2
        player.play(items)
        try await Task.sleep(for: .milliseconds(400))

        player.next()
        // Not yet: the mix waits for the next phrase boundary instead of cutting in mid-phrase.
        #expect(!player.isMixing)
        #expect(player.queue.current?.id == 0)
        let pending = try #require(player.pendingMixStart)
        #expect(abs(pending - 2.0) < 0.05)

        // The ticker starts it on the boundary.
        for _ in 0..<80 where !player.isMixing { try await Task.sleep(for: .milliseconds(50)) }
        #expect(player.isMixing)
        #expect(player.queue.current?.id == 1)
        #expect(player.pendingMixStart == nil)
        player.stop()
    }

    @Test(.timeLimit(.minutes(2))) func endOfSongMixSpansTheLastPhrase() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-phrase-end-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // 480 BPM with 8-bar phrases: a bar is 0.5 s, so a 16-bar phrase is 8 s.
        let items = Self.gridded(try Self.tones(16, albums: ["X", "Y"], in: directory), bpm: 480, barsPerPhrase: 8)
        let player = PlaybackController()
        player.volume = 0
        player.beatmatchEnabled = true
        player.crossfadeDuration = 8
        player.mixPhraseBars = 16
        player.play(items)
        try await Task.sleep(for: .seconds(3))
        #expect(!player.isMixing) // the last phrase has not started yet

        for _ in 0..<200 where !player.isMixing { try await Task.sleep(for: .milliseconds(50)) }
        #expect(player.isMixing)
        // The overlap is the whole phrase, not the old fixed length.
        #expect(abs((player.mixDisplay?.length ?? 0) - 8) < 0.2)
        player.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aSongStartsOnItsFirstKick() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-cue-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(6, albums: ["X", "Y"], in: directory).map { item in
            PlayableItem(id: item.id, url: item.url, title: item.title, artist: item.artist, album: item.album,
                         duration: item.duration, albumKey: item.albumKey, trackGain: item.trackGain, firstKick: 2.0)
        }
        let player = PlaybackController()
        player.volume = 0
        player.play(items)
        try await Task.sleep(for: .milliseconds(500))
        #expect(player.currentTime > 1.8 && player.currentTime < 3.2,
                "playback should start at the first kick, was \\(player.currentTime)")
        player.stop()

        let restored = PlaybackController()
        restored.volume = 0
        restored.restore(player.queue.snapshot, items: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }))
        restored.togglePlayPause()
        try await Task.sleep(for: .milliseconds(400))
        #expect(restored.currentTime >= 2, "restoring without a saved position should apply the first-kick cue")
        restored.stop()

        let atZero = PlaybackController()
        atZero.volume = 0
        atZero.restore(player.queue.snapshot, items: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }), position: 0)
        atZero.togglePlayPause()
        try await Task.sleep(for: .milliseconds(300))
        #expect(atZero.currentTime < 1)
        atZero.play(items, position: 0)
        try await Task.sleep(for: .milliseconds(300))
        #expect(atZero.currentTime < 1)
        atZero.stop()

        // A position asked for (a queue taken over from another device) wins over the cue.
        player.play(items, position: 4.5)
        try await Task.sleep(for: .milliseconds(500))
        #expect(player.currentTime > 4.3, "a requested position wins, was \\(player.currentTime)")
        player.stop()
    }

    /// Restore only the queue. Planning needs neither decoded files nor a playing deck.
    private func autoMixQueue(incomingBPM: Double, hasGrid: Bool = true) -> PlaybackController {
        let outgoing = PlayableItem(id: 1, url: URL(fileURLWithPath: "/unused-a"), title: "A", artist: "", album: "",
                                    duration: 100, bpm: 120, beatPhase: 0, beatsPerBar: 4, barsPerPhrase: 8,
                                    lastKick: 95.5, gridLocked: true)
        let incoming = PlayableItem(id: 2, url: URL(fileURLWithPath: "/unused-b"), title: "B", artist: "", album: "",
                                    duration: 100, bpm: incomingBPM, beatPhase: hasGrid ? 0 : nil,
                                    beatsPerBar: 4, barsPerPhrase: 8, gridLocked: hasGrid)
        var queue = PlayQueue()
        queue.set([outgoing, incoming])
        let player = PlaybackController()
        player.crossfadeDuration = 0
        player.isAutomixing = true
        player.restore(queue.snapshot, items: [1: outgoing, 2: incoming])
        return player
    }

    @Test func pyroAutoMixAloneSchedulesSixteenBarsThroughTheLastKick() throws {
        let player = autoMixQueue(incomingBPM: 124)
        #expect(player.crossfadeDuration == 0)
        #expect(!player.keyLockEnabled && !player.bassSwapEnabled)
        let plan = try #require(player.plannedTransition(at: 0))
        #expect(plan.phaseAligned && plan.phraseAligned)
        #expect(plan.echoDelay == nil)
        #expect(abs(plan.tempoRatio - 120.0 / 124.0) < 0.000001)
        // 16 bars at 120 BPM end at 96 s, leaving the four seconds of silence out.
        #expect(plan.outgoingStart == 64 && plan.length == 32)
        #expect(plan.incomingStart == 0)
        player.isAutomixing = false
        #expect(player.plannedTransition(at: 0) == nil)
    }

    @Test func pyroIgnoresOldFadeLengthsAndKeepsShortSongsAudible() throws {
        let player = autoMixQueue(incomingBPM: 124)
        player.crossfadeDuration = 30
        let plan = try #require(player.plannedTransition(at: 0))
        #expect(plan.phaseAligned && plan.length == 32)
        player.isAutomixing = false
        #expect(player.crossfadeDuration == 0)
        #expect(player.plannedTransition(at: 0) == nil)

        var a = try #require(player.queue.current)
        var b = try #require(player.queue.nextForSkip)
        a.duration = 8
        a.lastKick = nil
        a.barsPerPhrase = 1
        b.barsPerPhrase = 1
        b.firstKick = 2
        var queue = PlayQueue()
        queue.set([a, b])
        let short = PlaybackController()
        short.isAutomixing = true
        short.cueAtFirstKick = false
        short.restore(queue.snapshot, items: [1: a, 2: b])
        let brief = try #require(short.plannedTransition(at: 0))
        #expect(brief.outgoingStart >= 4 && brief.outgoingStart + brief.length <= 8)
        #expect(brief.phaseAligned && brief.incomingStart > 0)
    }

    @Test func pyroEchoIsReservedForKnownTempoJumps() throws {
        let jump = autoMixQueue(incomingBPM: 180)
        let echo = try #require(jump.plannedTransition(at: 0))
        #expect(!echo.phaseAligned && !echo.phraseAligned && echo.tempoRatio == 1)
        #expect(echo.echoDelay == 0.25) // Half of one outgoing beat.
        #expect(echo.length > 0 && echo.length <= 3)

        // The very same BPM tag without a beat grid cannot justify rhythmic effects.
        let unverified = autoMixQueue(incomingBPM: 180, hasGrid: false)
        let dry = try #require(unverified.plannedTransition(at: 0))
        #expect(!dry.phaseAligned && !dry.phraseAligned && dry.tempoRatio == 1)
        #expect(dry.echoDelay == nil)
        #expect(dry.length > 0 && dry.length <= 4)
        #expect(dry.outgoingStart + dry.length == 100) // The outro can continue past the last kick.
    }

    private func requestedQueue(_ outgoing: PlayableItem, _ incoming: PlayableItem) -> PlaybackController {
        var queue = PlayQueue()
        queue.set([outgoing, incoming])
        let player = PlaybackController()
        player.restore(queue.snapshot, items: [outgoing.id: outgoing, incoming.id: incoming])
        return player
    }

    private func requestedItem(id: Int64, duration: TimeInterval = 200, bpm: Double? = 120,
                               beatsPerBar: Int? = 4, barsPerPhrase: Int? = 8,
                               beatPhase: TimeInterval? = 0, gridLocked: Bool? = true,
                               gridStability: String? = nil, albumKey: String? = nil) -> PlayableItem {
        PlayableItem(id: id, url: URL(fileURLWithPath: "/unused-requested-\(id)"), title: "Track \(id)",
                     artist: "Artist", album: albumKey ?? "Album", duration: duration, albumKey: albumKey,
                     bpm: bpm, beatPhase: beatPhase, beatsPerBar: beatsPerBar, barsPerPhrase: barsPerPhrase,
                     firstKick: beatPhase, lastKick: duration - 0.5, beatConfidence: 1,
                     downbeatConfidence: 1, gridStability: gridStability, phraseStartBar: 0,
                     gridLocked: gridLocked)
    }

    static func waitForPlayback(upTo seconds: TimeInterval, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(condition(), "Timed out waiting for playback state.")
    }

    static func tone(seconds: TimeInterval, sampleRate: Double, album: String, in directory: URL) throws -> PlayableItem {
        let url = directory.appendingPathComponent("tone-\(UUID().uuidString).wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let frames = AVAudioFrameCount(sampleRate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0..<2 {
            for index in 0..<Int(frames) {
                buffer.floatChannelData![channel][index] = 0.0005 * sin(2 * .pi * 440 * Float(index) / Float(sampleRate))
            }
        }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
                                       AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
        return PlayableItem(id: Int64.random(in: 1...1_000_000), url: url, title: url.lastPathComponent,
                            artist: "Artist", album: album, duration: seconds, sampleRate: sampleRate, albumKey: album)
    }

    @Test func nextTransitionBarsNormalizeToTheSupportedSet() {
        let player = PlaybackController()
        #expect(player.nextTransitionBars == 8)
        #expect(PlaybackController.supportedTransitionBars == [8, 12, 16, 24])
        for bars in PlaybackController.supportedTransitionBars {
            player.nextTransitionBars = bars
            #expect(player.nextTransitionBars == bars)
        }
        for (requested, expected) in [(0, 8), (10, 8), (14, 12), (20, 16), (23, 24), (100, 24)] {
            player.nextTransitionBars = requested
            #expect(player.nextTransitionBars == expected)
        }
    }

    @Test(arguments: [8, 12, 16, 24])
    func requestedNextPlansTheExactSelectedBarsAt120BPM(bars: Int) throws {
        let player = requestedQueue(requestedItem(id: 1), requestedItem(id: 2))
        player.nextTransitionBars = bars
        let plan = player.plannedNextTransition(to: try #require(player.queue.nextForSkip), at: 0.1)
        #expect(plan.outgoingStart == 2)
        #expect(plan.length == Double(bars) * 2)
        #expect(plan.tempoRatio == 1)
        #expect(plan.phaseAligned && !plan.phraseAligned)
        #expect(plan.echoDelay == nil)
    }

    @Test func requestedTwelveBarsAreNotSnappedToAnEightBarPhrase() throws {
        let player = requestedQueue(requestedItem(id: 1), requestedItem(id: 2, barsPerPhrase: 8))
        player.nextTransitionBars = 12
        let plan = player.plannedNextTransition(to: try #require(player.queue.nextForSkip), at: 0.1)
        #expect(plan.length == 24)
        #expect(plan.outgoingStart == 2 && !plan.phraseAligned)
    }

    @Test func requestedPhraseStartIsPreferredOnlyWithinOneBar() throws {
        let player = requestedQueue(requestedItem(id: 1), requestedItem(id: 2))
        let next = try #require(player.queue.nextForSkip)
        let phrase = player.plannedNextTransition(to: next, at: 14.1)
        #expect(phrase.outgoingStart == 16 && phrase.phraseAligned)
        let oneBarWait = player.plannedNextTransition(to: next, at: 12.1)
        #expect(oneBarWait.outgoingStart == 16 && oneBarWait.phraseAligned)
        let bar = player.plannedNextTransition(to: next, at: 0.1)
        #expect(bar.outgoingStart == 2 && !bar.phraseAligned)
    }

    @Test func requestedFallbackUsesGridThenBPMThenDefaultTiming() throws {
        let grid = requestedQueue(requestedItem(id: 1), requestedItem(id: 2, beatPhase: nil, gridLocked: nil))
        let gridPlan = grid.plannedNextTransition(to: try #require(grid.queue.nextForSkip), at: 0.1)
        #expect(gridPlan.length == 16 && !gridPlan.phaseAligned && gridPlan.tempoRatio == 1 && gridPlan.echoDelay == nil)

        let bpm = requestedQueue(requestedItem(id: 1, beatPhase: nil, gridLocked: nil),
                                 requestedItem(id: 2, beatPhase: nil, gridLocked: nil))
        let bpmPlan = bpm.plannedNextTransition(to: try #require(bpm.queue.nextForSkip), at: 0.1)
        #expect(bpmPlan.length == 16 && !bpmPlan.phaseAligned && bpmPlan.tempoRatio == 1 && bpmPlan.echoDelay == nil)

        let untimed = requestedQueue(requestedItem(id: 1, bpm: nil, beatPhase: nil, gridLocked: nil),
                                     requestedItem(id: 2, bpm: nil, beatPhase: nil, gridLocked: nil))
        let untimedPlan = untimed.plannedNextTransition(to: try #require(untimed.queue.nextForSkip), at: 0.1)
        #expect(untimedPlan.length == 16 && !untimedPlan.phaseAligned && untimedPlan.tempoRatio == 1 && untimedPlan.echoDelay == nil)
    }

    @Test func requestedMatchingRejectsUnstableIncompatibleAndTooFastGrids() throws {
        let unstable = requestedQueue(requestedItem(id: 1, gridLocked: nil, gridStability: "drifting"),
                                      requestedItem(id: 2))
        let unstablePlan = unstable.plannedNextTransition(to: try #require(unstable.queue.nextForSkip), at: 0.1)
        #expect(!unstablePlan.phaseAligned && unstablePlan.tempoRatio == 1 && unstablePlan.echoDelay == nil)

        let incompatible = requestedQueue(requestedItem(id: 1), requestedItem(id: 2, beatsPerBar: 3))
        let incompatiblePlan = incompatible.plannedNextTransition(to: try #require(incompatible.queue.nextForSkip), at: 0.1)
        #expect(!incompatiblePlan.phaseAligned && incompatiblePlan.tempoRatio == 1 && incompatiblePlan.echoDelay == nil)

        let tooFast = requestedQueue(requestedItem(id: 1), requestedItem(id: 2, bpm: 128))
        let tooFastPlan = tooFast.plannedNextTransition(to: try #require(tooFast.queue.nextForSkip), at: 0.1)
        #expect(!tooFastPlan.phaseAligned && tooFastPlan.tempoRatio == 1 && tooFastPlan.echoDelay == nil)
        #expect(tooFastPlan.length == 16)
    }

    @Test func requestedSameAlbumPlanDoesNotChangeNaturalGaplessBehavior() throws {
        let player = requestedQueue(requestedItem(id: 1, albumKey: "same"), requestedItem(id: 2, albumKey: "same"))
        player.crossfadeDuration = 1
        #expect(player.plannedTransition(at: 0) == nil)
        let plan = player.plannedNextTransition(to: try #require(player.queue.nextForSkip), at: 0.1)
        #expect(plan.phaseAligned && plan.length == 16)
    }

    @Test func requestedPlanClipsShortIncomingAndNearEndOutgoingMusic() throws {
        let short = requestedQueue(requestedItem(id: 1, duration: 3), requestedItem(id: 2, duration: 1))
        let clipped = short.plannedNextTransition(to: try #require(short.queue.nextForSkip), at: 0)
        #expect(clipped.length > 0 && clipped.length <= 1)
        #expect(clipped.outgoingStart + clipped.length <= 3.000001)

        let ending = requestedQueue(requestedItem(id: 1, duration: 10), requestedItem(id: 2))
        let nearEnd = ending.plannedNextTransition(to: try #require(ending.queue.nextForSkip), at: 9)
        #expect(!nearEnd.phaseAligned && nearEnd.tempoRatio == 1 && nearEnd.echoDelay == nil)
        #expect(nearEnd.outgoingStart == 9 && nearEnd.length == 1)
    }

    @Test(.timeLimit(.minutes(1))) func oneShotNextMixesWithoutEnablingAutoMix() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-one-shot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(4, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.oneShotNextEnabled = true
        player.play(items)
        defer { player.stop() }
        try await Task.sleep(for: .milliseconds(200))
        player.next()
        // The handoff is committed only after the incoming deck renders its first frame.
        try await Self.waitForPlayback(upTo: 2) { player.isMixing }
        #expect(player.queue.current?.id == 1)
        #expect(!player.isAutomixing && !player.beatmatchEnabled)
        try await Self.waitForPlayback(upTo: 6) { !player.isMixing }
        #expect(!player.isAutomixing && !player.beatmatchEnabled)
    }

    @Test(.timeLimit(.minutes(1))) func disabledOneShotNextPreservesHardSkip() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-hard-skip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(3, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        var callbacks = 0
        player.onWillStartMix = { callbacks += 1 }
        player.play(items)
        defer { player.stop() }
        try await Task.sleep(for: .milliseconds(200))
        player.next()
        #expect(player.queue.current?.id == 1)
        #expect(!player.isMixing && callbacks == 0)
    }

    @Test(.timeLimit(.minutes(1))) func oneShotNextMixesSameAlbumTracks() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-one-shot-album-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(3, albums: ["same", "same"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.oneShotNextEnabled = true
        player.play(items)
        defer { player.stop() }
        try await Task.sleep(for: .milliseconds(200))
        player.next()
        try await Self.waitForPlayback(upTo: 2) { player.isMixing }
        #expect(player.queue.current?.id == 1)
    }

    @Test(.timeLimit(.minutes(1))) func oneShotNextEscapesRepeatOne() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-one-shot-repeat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(3, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.oneShotNextEnabled = true
        player.repeatMode = .one
        player.play(items)
        defer { player.stop() }
        try await Task.sleep(for: .milliseconds(200))
        player.next()
        try await Self.waitForPlayback(upTo: 2) { player.isMixing }
        #expect(player.queue.current?.id == 1)
    }

    @Test(.timeLimit(.minutes(1))) func repeatedOneShotNextReplacesThePendingRequest() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-one-shot-repeat-next-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = Self.gridded(try Self.tones(5, albums: ["X", "Y", "Z"], in: directory), bpm: 240, barsPerPhrase: 8)
        let player = PlaybackController()
        player.volume = 0
        player.oneShotNextEnabled = true
        player.play(items)
        defer { player.stop() }
        try await Task.sleep(for: .milliseconds(150))
        player.next()
        #expect(player.pendingMixStart != nil && player.queue.current?.id == 0)
        player.next()
        #expect(player.pendingMixStart != nil && player.queue.current?.id == 0)
        try await Self.waitForPlayback(upTo: 3) { player.isMixing && player.queue.current?.id == 1 }
        player.next()
        try await Self.waitForPlayback(upTo: 4) { player.isMixing && player.queue.current?.id == 2 }
        #expect(!player.isAutomixing && !player.beatmatchEnabled)
    }

    @Test(.timeLimit(.minutes(1))) func oneShotNextWithNoNextStopsWithoutCallingTheMixCallback() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-one-shot-none-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(2, albums: ["X"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.oneShotNextEnabled = true
        var callbacks = 0
        player.onWillStartMix = { callbacks += 1 }
        player.play(items)
        defer { player.stop() }
        try await Task.sleep(for: .milliseconds(200))
        player.next()
        #expect(player.state == .stopped && callbacks == 0 && !player.isMixing)
    }

    @Test(.timeLimit(.minutes(1))) func oneShotNextSuppressesLateGaplessEnqueuesAndResumesAfterCompletion() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-one-shot-gapless-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = Self.gridded(try Self.tones(3, albums: ["X", "Y", "Z"], in: directory), bpm: 240, barsPerPhrase: 8)
        let player = PlaybackController()
        player.volume = 0
        player.oneShotNextEnabled = true
        ReadAhead.shared.isEnabled = true
        defer { ReadAhead.shared.isEnabled = false }
        player.play(items)
        defer { player.stop() }
        try await Self.waitForPlayback(upTo: 2) { player.hasEnqueuedNext }
        try await Task.sleep(for: .milliseconds(100))
        player.next()
        #expect(player.isGaplessEnqueueSuppressed)
        #expect(!player.hasEnqueuedNext)
        // A ReadAhead completion that arrives after Next must not put the old decoder back.
        player.enqueueNextForGapless()
        #expect(!player.hasEnqueuedNext)
        try await Self.waitForPlayback(upTo: 3) { player.isMixing && player.queue.current?.id == 1 }
        try await Self.waitForPlayback(upTo: 5) { !player.isMixing }
        #expect(!player.isGaplessEnqueueSuppressed)
        try await Self.waitForPlayback(upTo: 3) { player.hasEnqueuedNext }
        #expect(player.enqueuedNextItem?.id == 2)
    }

    @Test(.timeLimit(.minutes(1))) func oneShotNextDefersUntilBitPerfectDeviceRestoreSettles() async throws {
        guard let device = OutputDevice.systemDefault else { return }
        let directory = URL.temporaryDirectory.appending(path: "nu-one-shot-bitperfect-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var first = try Self.tone(seconds: 4, sampleRate: device.sampleRate, album: "X", in: directory)
        var second = try Self.tone(seconds: 4, sampleRate: device.sampleRate, album: "Y", in: directory)
        first.id = 1_001
        second.id = 1_002
        let items = [first, second]
        let player = PlaybackController()
        player.volume = 0
        player.oneShotNextEnabled = true
        player.bitPerfect = true
        defer { player.stop(); player.bitPerfect = false }
        player.play(items)
        try await Self.waitForPlayback(upTo: 3) { player.state == .playing && player.currentTime > 0.05 }

        let (stream, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let blocker = player.scheduleDeviceChange {
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
            return true
        }
        var callbacks = 0
        player.onWillStartMix = {
            callbacks += 1
            player.bitPerfect = false
        }
        player.next()
        #expect(callbacks == 1 && !player.bitPerfect)
        #expect(player.isGaplessEnqueueSuppressed && !player.isMixing)
        try await Task.sleep(for: .milliseconds(150))
        #expect(!player.isMixing, "Next must not start a second deck while the device clock is moving")
        continuation.finish()
        _ = await blocker.value
        try await Self.waitForPlayback(upTo: 4) { player.isMixing }
        #expect(player.queue.current?.id == 1_002)
        #expect(!player.isAutomixing && !player.beatmatchEnabled)
    }

    @Test(.timeLimit(.minutes(1))) func oneShotTempoReturnsWhileAutoMixStaysOff() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-one-shot-tempo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var items = Self.gridded(try Self.tones(12, albums: ["X", "Y"], in: directory), bpm: 480, barsPerPhrase: 8)
        items[1].bpm = 496
        let player = PlaybackController()
        player.volume = 0
        player.oneShotNextEnabled = true
        player.play(items)
        defer { player.stop() }
        try await Task.sleep(for: .milliseconds(150))
        player.next()
        try await Self.waitForPlayback(upTo: 3) { player.isMixing }
        let matched = 480.0 / 496.0
        #expect(abs(player.currentDeckRate - matched) < 0.0001)
        try await Self.waitForPlayback(upTo: 6) { !player.isMixing }
        #expect(!player.isAutomixing && !player.beatmatchEnabled)
        #expect(abs(player.currentDeckRate - matched) < 0.0001)
        try await Self.waitForPlayback(upTo: 2) { player.currentDeckRate > matched + 0.005 }
        #expect(!player.isAutomixing && !player.beatmatchEnabled)
        try await Self.waitForPlayback(upTo: 5) { player.currentDeckRate == 1 }
    }

    @Test(.timeLimit(.minutes(1))) func pendingOneShotReplansWhenAnalysisChanges() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-one-shot-replan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = Self.gridded(try Self.tones(10, albums: ["X", "Y"], in: directory), bpm: 120, barsPerPhrase: 8)
        let player = PlaybackController()
        player.volume = 0
        player.oneShotNextEnabled = true
        player.play(items)
        defer { player.stop() }
        try await Task.sleep(for: .milliseconds(150))
        player.next()
        #expect(player.pendingMixStart != nil)
        var updated = try #require(player.queue.current)
        updated.beatPhase = 0.5
        player.updateAnalysis(from: updated)
        let replanned = try #require(player.pendingMixStart)
        #expect(abs(replanned - 2.5) < 0.001)
        #expect(!player.isAutomixing && !player.beatmatchEnabled)
    }

    @Test(.timeLimit(.minutes(1))) func legacyMixCommandDoesNotCallTheOneShotCallback() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-legacy-mix-callback-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(3, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.crossfadeDuration = 1
        var callbacks = 0
        player.onWillStartMix = { callbacks += 1 }
        player.play(items)
        defer { player.stop() }
        try await Task.sleep(for: .milliseconds(200))
        player.mixNextNow()
        try await Self.waitForPlayback(upTo: 2) { player.isMixing }
        #expect(callbacks == 0)
    }

    #if os(macOS)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NU_PYRO_OUTPUT"] != nil), .timeLimit(.minutes(1)))
    func pyroNextMixesFourBarsRestoresTempoThenEchoesAcrossAJump() async throws {
        let rawID = try #require(ProcessInfo.processInfo.environment["NU_PYRO_OUTPUT"])
        let output = OutputDevice(id: try #require(UInt32(rawID)))
        try #require(output.name == "BlackHole 2ch", "This test requires a private BlackHole 2ch output.")
        let directory = URL.temporaryDirectory.appending(path: "nu-pyro-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let tones = try Self.tones(40, albums: ["X", "Y", "Z"], in: directory)
        var items = Self.gridded(tones, bpm: 240, barsPerPhrase: 8)
        items[1].bpm = 248
        items[2].bpm = 180
        let player = PlaybackController()
        try player.routeOutput(to: output)
        defer { player.stop() }
        player.volume = 0.2
        player.isAutomixing = true
        player.play(items)

        func wait(upTo seconds: Double, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(condition(), "Playback timed out. Last error was \(player.lastError ?? "none")")
        }

        player.repeatMode = .one
        // A bar is one second. Next should not wait for the eight-second phrase.
        try await wait(upTo: 3) { player.currentTime > 0.15 }
        player.next()
        let pending = try #require(player.pendingMixStart)
        #expect(abs(pending - 1) < 0.001)
        player.playLater([items[0]])
        #expect(player.pendingMixStart == pending)
        try await wait(upTo: 3) { player.isMixing }
        let overlap = try #require(player.mixDisplay)
        #expect(overlap.phaseAligned && !overlap.phraseAligned)
        let renderError = try #require(overlap.renderStartError)
        #expect(abs(renderError) <= 0.001)
        #expect(overlap.echoDelay == nil && overlap.length == 4)
        #expect(player.queue.current?.id == 1)
        #expect(player.queue.nextForAutoAdvance?.id == 1)
        player.repeatMode = .off
        let matched = 240.0 / 248.0
        #expect(abs(player.currentDeckRate - matched) < 0.0001)
        try await wait(upTo: 5) { player.mixProgress >= 0.8 }
        #expect(abs(player.currentDeckRate - matched) < 0.0001)

        try await wait(upTo: 2) { !player.isMixing }
        let finished = ContinuousClock.now
        let eightBars = 8 * 4 * 60.0 / 248.0
        try await Task.sleep(for: .seconds(eightBars / 2))
        #expect(player.currentDeckRate > matched + 0.005 && player.currentDeckRate < 0.995)
        try await wait(upTo: 6) { player.currentDeckRate == 1 }
        let recovery = ContinuousClock.now - finished
        #expect(recovery >= .seconds(eightBars - 0.5) && recovery <= .seconds(eightBars + 0.5))

        player.next()
        try await wait(upTo: 2) { player.isMixing }
        let jump = try #require(player.mixDisplay)
        #expect(jump.echoDelay != nil && !jump.phaseAligned)
        #expect(player.currentDeckRate == 1)
        try await wait(upTo: 4) { !player.isMixing }
        #expect(player.state == .playing && player.queue.current?.id == 2)
        #expect(player.mixDisplay == nil && player.currentDeckRate == 1)

        // The appended first song requests another echo. Disabling the mode
        // while it runs must close the effect and restore gapless playback.
        player.next()
        try await wait(upTo: 2) { player.isMixing }
        player.isAutomixing = false
        #expect(!player.isMixing && player.pendingMixStart == nil)
        #expect(player.currentDeckRate == 1 && player.mixDisplay == nil)
        #expect(player.deckGains.allSatisfy { $0 == 0 })
    }
    #endif

    @Test(.timeLimit(.minutes(2))) func aSongTooFarAwayIsNotStretched() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-far-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // 120 then 150 BPM: a quarter faster, far outside the 8 percent the app will stretch.
        let items = try Self.tones(12, albums: ["X", "Y"], in: directory).enumerated().map { index, item in
            PlayableItem(id: item.id, url: item.url, title: item.title, artist: item.artist, album: item.album,
                         duration: item.duration, albumKey: item.albumKey, trackGain: item.trackGain,
                         bpm: index == 0 ? 120 : 150, beatPhase: 0, beatsPerBar: 4, barsPerPhrase: 8)
        }
        let player = PlaybackController()
        player.volume = 0
        player.beatmatchEnabled = true
        player.isAutomixing = true
        player.crossfadeDuration = 2
        player.play(items)
        try await Task.sleep(for: .milliseconds(400))
        player.next()
        // The mix is armed until its first rendered frame, then the fade runs to its natural end.
        try await Self.waitForPlayback(upTo: 4) { player.isMixing }
        try await Self.waitForPlayback(upTo: 10) { !player.isMixing }
        #expect(player.queue.current?.id == 1)
        #expect(abs(player.deckMatchRates[player.currentDeckIndex] - 1) < 0.001, "a song that cannot be matched plays at its own speed")
        player.stop()
    }

    @Test(.timeLimit(.minutes(1))) func clearUpNextKeepsTheSongPlaying() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-clear-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(6, albums: ["X", "Y", "Z"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.play(items)
        try await Task.sleep(for: .milliseconds(400))
        #expect(player.queue.items.count == 3)

        player.clearUpNext()
        #expect(player.queue.items.count == 1)
        #expect(player.queue.current?.id == 0)
        #expect(player.queue.nextForAutoAdvance == nil)
        #expect(player.state == .playing)
        player.stop()
    }

    @Test(.timeLimit(.minutes(1))) func crossfaderStartsTheNextSongAndBlendsByHand() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-xfader-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(6, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0.5
        player.play(items)
        try await Task.sleep(for: .milliseconds(400))
        #expect(!player.isMixing)
        #expect(player.crossfader == 0) // the first deck plays alone

        // Dragging the fader away from the playing deck brings the next song in to blend with.
        player.setCrossfader(0.75)
        // The manual blend begins once the incoming deck has rendered its first frame.
        try await Self.waitForPlayback(upTo: 2) { player.isMixing }
        #expect(player.isManualMix)
        #expect(player.queue.current?.id == 1)
        let outgoing = 0.5 * cos(0.75 * Double.pi / 2)
        let incoming = 0.5 * sin(0.75 * Double.pi / 2)
        #expect(abs(Double(player.deckOutputVolumes[0]) - outgoing) < 0.01)
        #expect(abs(Double(player.deckOutputVolumes[1]) - incoming) < 0.01)

        // The volume reaches both decks while the blend is held.
        player.volume = 0.25
        #expect(abs(Double(player.deckOutputVolumes[0]) - outgoing / 2) < 0.01)
        #expect(abs(Double(player.deckOutputVolumes[1]) - incoming / 2) < 0.01)

        // Fully onto the incoming deck: the mix is over and the outgoing deck is silent.
        player.setCrossfader(1)
        #expect(!player.isMixing)
        #expect(!player.isManualMix)
        #expect(abs(Double(player.deckOutputVolumes[1]) - 0.25) < 0.01)
        #expect(abs(Double(player.deckOutputVolumes[0])) < 0.001)
        #expect(player.crossfader == 1)
        player.stop()
    }

    @Test(.timeLimit(.minutes(1))) func volumeChangeDuringAnAutomaticMixReachesBothDecks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-xfader-auto-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(8, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0.5
        player.crossfadeDuration = 4
        player.play(items)
        try await Task.sleep(for: .milliseconds(400))
        player.mixNextNow()
        try await Self.waitForPlayback(upTo: 2) { player.isMixing }
        try await Task.sleep(for: .milliseconds(300))

        // The fader follows the mix.
        #expect(player.crossfader > 0 && player.crossfader < 1)
        #expect(abs(player.crossfader - player.mixProgress) < 0.001)

        // Turn the volume down mid-mix: both decks follow on equal-power curves (their squares sum to the volume's).
        player.volume = 0.2
        try await Task.sleep(for: .milliseconds(150))
        let a = Double(player.deckOutputVolumes[0]), b = Double(player.deckOutputVolumes[1])
        #expect(abs((a * a + b * b) - 0.04) < 0.005)
        player.stop()
    }

    @Test(.timeLimit(.minutes(1))) func grabbingTheCrossfaderTakesOverAnAutomaticMix() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-xfader-take-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(8, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0.2
        player.crossfadeDuration = 4
        player.play(items)
        try await Task.sleep(for: .milliseconds(400))
        player.mixNextNow()
        try await Self.waitForPlayback(upTo: 2) { player.isMixing }
        try await Task.sleep(for: .milliseconds(200))

        player.setCrossfader(0.3)
        #expect(player.isManualMix)
        let held = player.crossfader
        try await Task.sleep(for: .milliseconds(500))
        // The automation no longer moves the fader, and the mix stays open for the user to finish.
        #expect(player.crossfader == held)
        #expect(player.isMixing)
        #expect(abs(Double(player.deckOutputVolumes[1]) - 0.2 * sin(0.3 * Double.pi / 2)) < 0.01)
        player.stop()
    }

    @Test(.timeLimit(.minutes(1))) func mixNextNowStartsTheOverlapImmediately() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-mixnow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(4, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.crossfadeDuration = 1.5
        player.beatmatchEnabled = true
        player.play(items)
        try await Task.sleep(for: .milliseconds(500))
        player.mixNextNow()
        try await Self.waitForPlayback(upTo: 2) { player.isMixing }
        #expect(player.queue.current?.id == 1) // the queue hands over when the overlap starts
        for _ in 0..<60 where player.isMixing { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!player.isMixing)
        #expect(player.state == .playing)
        player.stop()
    }

    @Test(.timeLimit(.minutes(1))) func mixCommandWorksWithCrossfadeOff() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-mixoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(4, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        // Crossfade off: the explicit command still uses a 30 s length, clipped to the song's remaining time.
        player.crossfadeDuration = 0
        player.play(items)
        try await Task.sleep(for: .milliseconds(400))
        player.mixNextNow()
        try await Self.waitForPlayback(upTo: 2) { player.isMixing }
        for _ in 0..<100 where player.isMixing { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!player.isMixing)
        player.stop()
    }

    @Test(.timeLimit(.minutes(2))) func thirtySecondBeatmatchedMixToNextTrack() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-30mix-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let tracks = try Self.tones(60, albums: ["X", "Y"], in: directory)
        // Measured grids: phase-aligned downbeats at 0.2 s, 120 BPM, matching keys not needed for the mix.
        let items = tracks.enumerated().map { index, item in
            var copy = item
            copy.bpm = 120
            copy.beatPhase = 0.2
            copy.musicalKey = MusicalKey(tonic: 9, isMinor: index == 0)
            return copy
        }
        let player = PlaybackController()
        player.volume = 0
        player.crossfadeDuration = 30
        player.beatmatchEnabled = true
        player.bassSwapEnabled = true
        player.play(items)
        try await Task.sleep(for: .milliseconds(700))
        let started = ContinuousClock.now
        player.mixNextNow()
        try await Self.waitForPlayback(upTo: 2) { player.isMixing }
        #expect(player.queue.current?.id == 1)
        try await Task.sleep(for: .seconds(5))
        let progress = player.mixProgress
        #expect(progress > 0.1 && progress < 0.3, "progress after 5 s is \(progress)")
        for _ in 0..<800 where player.isMixing { try await Task.sleep(for: .milliseconds(50)) }
        let elapsed = ContinuousClock.now - started
        #expect(!player.isMixing)
        #expect(elapsed > .seconds(28) && elapsed < .seconds(35))
        #expect(player.state == .playing)
        player.stop()
    }

    @Test(.timeLimit(.minutes(1))) func keepsAlbumsGaplessWithCrossfadeOn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-album-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(2, albums: ["X", "X"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.crossfadeDuration = 1
        let run = try await Self.timeline(player, items)
        let second = try #require(run.starts[1])
        #expect(second > 1.7, "second song started at \(second) s (no fade within an album)")
        #expect((run.end ?? 0) > 3.6)
    }

    @Test(.timeLimit(.minutes(1))) func readsTheNextSongAheadAndPlaysItFromMemory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-ahead-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(2, albums: ["X", "X", "X"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        // Off (the default): nothing is read into memory.
        player.play(items)
        try await Task.sleep(for: .milliseconds(300))
        #expect(ReadAhead.shared.data(for: items[1].url) == nil)
        player.stop()
        ReadAhead.shared.isEnabled = true
        defer { ReadAhead.shared.isEnabled = false }
        player.play(items)
        // The second song is read while the first plays; the third is not read yet.
        for _ in 0..<20 where ReadAhead.shared.data(for: items[1].url) == nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(ReadAhead.shared.data(for: items[1].url) != nil)
        #expect(ReadAhead.shared.data(for: items[2].url) == nil)
        player.stop()
        #expect(ReadAhead.shared.data(for: items[1].url) == nil, "stopped: nothing is kept in memory")
        let run = try await Self.timeline(player, items)
        let second = try #require(run.starts[1])
        let third = try #require(run.starts[2])
        #expect(abs((third - second) - 2) < 0.3, "the songs follow each other gaplessly (\(third - second) s apart)")
        #expect(player.lastError == nil)
    }

    @Test(.timeLimit(.minutes(1))) func bitPerfectFollowsTheFileRate() async throws {
        guard let device = OutputDevice.systemDefault, device.supports(sampleRate: 48_000) else { return }
        let rates = device.availableSampleRates.map(\.lowerBound).filter { $0 != 48_000 }
        guard let other = rates.first(where: { $0 == 44_100 }) ?? rates.first else { return }
        let original = device.sampleRate
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-bp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Nearly silent tones keep this hardware test quiet even when volume falls back to the deck mixers.
        func tone(_ name: String, rate: Double) throws -> PlayableItem {
            let url = directory.appendingPathComponent(name)
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
            let frames = AVAudioFrameCount(rate * 1.5)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            for c in 0..<2 { for i in 0..<Int(frames) { buffer.floatChannelData![c][i] = 0.0005 * sin(2 * .pi * 440 * Float(i) / Float(rate)) } }
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
                                           AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
            let file = try AVAudioFile(forWriting: url, settings: settings)
            try file.write(from: buffer)
            return PlayableItem(id: Int64(rate), url: url, title: name, artist: "A", album: name, duration: 1.5, sampleRate: rate, bitDepth: 16)
        }
        let first = try tone("other.wav", rate: other), second = try tone("48k.wav", rate: 48_000)

        let player = PlaybackController()
        player.volume = 0
        player.equalizerEnabled = true
        player.crossfadeDuration = 3
        let chosenVolume = player.volume
        player.bitPerfect = true
        defer { player.stop(); player.bitPerfect = false }
        #expect(player.volume == (device.volume ?? chosenVolume),
                 "the slider shows the device volume when available, otherwise keeps the app volume")

        func wait(upTo seconds: Double, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(condition(), "Timed out waiting for bit-perfect playback.")
        }

        var rateAtStart: [Int64: Double] = [:]
        player.onItemStarted = { item in rateAtStart[item.id] = device.sampleRate }
        player.play([first, second])
        try await wait(upTo: 3) { rateAtStart[Int64(other)] != nil }
        #expect(device.sampleRate == other, "device at \(device.sampleRate) for a \(other) Hz file")
        #expect(player.output.isBitPerfect || !player.output.notes.isEmpty)
        #expect(rateAtStart[Int64(other)] == other)
        // No crossfade in bit-perfect mode, and the device moved to 48 kHz for the second song.
        try await wait(upTo: 5) { rateAtStart[48_000] != nil }
        #expect(rateAtStart[48_000] == 48_000)
        try await wait(upTo: 1) { player.lastError == nil }
        player.bitPerfect = false
        try await wait(upTo: 3) { abs(device.sampleRate - original) < 1 }
        #expect(abs(device.sampleRate - original) < 1, "the device goes back to \(original) Hz")
        #expect(OutputDevice.systemDefault?.hogOwner != ProcessInfo.processInfo.processIdentifier)
    }

    @Test(.enabled(if: OutputDevice.systemDefault.map { $0.volume == nil } == true))
    func bitPerfectFallsBackToDeckVolumeWhenDeviceHasNoVolumeControl() throws {
        let device = try #require(OutputDevice.systemDefault)
        #expect(device.volume == nil)
        let player = PlaybackController()
        let restoredVolume = player.volume
        defer {
            player.stop()
            player.bitPerfect = false
            player.volume = restoredVolume
        }

        player.bitPerfect = true
        player.volume = 0.35
        #expect(player.volume == 0.35)
        #expect(abs(Double(player.deckOutputVolumes[player.activeDeckIndex]) - 0.35) < 0.001)

        player.volume = 0
        #expect(player.volume == 0)
        #expect(abs(Double(player.deckOutputVolumes[player.activeDeckIndex])) < 0.001)

        player.volume = restoredVolume
        #expect(player.volume == restoredVolume)
        #expect(abs(Double(player.deckOutputVolumes[player.activeDeckIndex]) - Double(restoredVolume)) < 0.001)
    }

    #if os(macOS)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NU_PYRO_OUTPUT"] != nil), .timeLimit(.minutes(1)))
    func pyroBitPerfectRestoresDeviceVolumeOnToggleOff() throws {
        let rawID = try #require(ProcessInfo.processInfo.environment["NU_PYRO_OUTPUT"])
        let output = OutputDevice(id: try #require(UInt32(rawID)))
        try #require(output.name == "BlackHole 2ch", "This test requires a private BlackHole 2ch output.")
        let originalDeviceVolume = try #require(output.volume, "BlackHole 2ch must expose a volume control.")
        let systemDefaultID = OutputDevice.systemDefault?.id
        defer { output.setVolume(originalDeviceVolume) }

        let player = PlaybackController()
        try player.routeOutput(to: output)
        defer {
            player.stop()
            player.bitPerfect = false
        }

        player.volume = 0.35
        player.bitPerfect = true
        player.volume = 0.2
        #expect(abs(Double(output.volume ?? -1) - 0.2) < 0.001)
        #expect(abs(Double(player.deckOutputVolumes[player.activeDeckIndex]) - 1) < 0.001)

        player.bitPerfect = false
        #expect(abs(Double(output.volume ?? -1) - Double(originalDeviceVolume)) < 0.001)
        #expect(player.volume == 0.2)
        #expect(abs(Double(player.deckOutputVolumes[player.activeDeckIndex]) - 0.2) < 0.001)
        #expect(OutputDevice.systemDefault?.id == systemDefaultID)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["NU_PYRO_OUTPUT"] != nil
        && ProcessInfo.processInfo.environment["NU_PYRO_OUTPUT_ALT"] != nil), .timeLimit(.minutes(1)))
    func pyroBitPerfectRestoresOriginalDeviceVolumeAfterOutputChange() throws {
        let originalRawID = try #require(ProcessInfo.processInfo.environment["NU_PYRO_OUTPUT"])
        let replacementRawID = try #require(ProcessInfo.processInfo.environment["NU_PYRO_OUTPUT_ALT"])
        let original = OutputDevice(id: try #require(UInt32(originalRawID)))
        let replacement = OutputDevice(id: try #require(UInt32(replacementRawID)))
        try #require(original.id != replacement.id, "The two output devices must be different.")
        try #require(original.name == "BlackHole 2ch", "NU_PYRO_OUTPUT must name BlackHole 2ch.")
        try #require(replacement.name == "Mac mini Speakers", "NU_PYRO_OUTPUT_ALT must name Mac mini Speakers.")
        let savedOriginalVolume = try #require(original.volume, "BlackHole 2ch must expose a volume control.")
        let savedReplacementVolume = try #require(replacement.volume, "Mac mini Speakers must expose a volume control.")
        let systemDefaultID = OutputDevice.systemDefault?.id
        defer {
            original.setVolume(savedOriginalVolume)
            replacement.setVolume(savedReplacementVolume)
        }

        // Distinct known levels make it obvious which device receives the restoration write.
        original.setVolume(0.9)
        replacement.setVolume(0.4)
        let player = PlaybackController()
        try player.routeOutput(to: original)
        defer {
            player.stop()
            player.bitPerfect = false
        }

        player.volume = 0.35
        player.bitPerfect = true
        player.volume = 0.2
        #expect(abs(Double(original.volume ?? -1) - 0.2) < 0.001)
        #expect(abs(Double(player.deckOutputVolumes[player.activeDeckIndex]) - 1) < 0.001)

        try player.routeOutput(to: replacement)
        #expect(player.outputDeviceName == replacement.name)
        #expect(abs(Double(replacement.volume ?? -1) - 0.4) < 0.001)

        player.bitPerfect = false
        #expect(abs(Double(original.volume ?? -1) - 0.9) < 0.001)
        #expect(abs(Double(replacement.volume ?? -1) - 0.4) < 0.001)
        #expect(player.volume == 0.2)
        #expect(abs(Double(player.deckOutputVolumes[player.activeDeckIndex]) - 0.2) < 0.001)
        #expect(OutputDevice.systemDefault?.id == systemDefaultID)
    }
    #endif

    /// The position follows what is heard: it trails the rendered audio by the chain's delay (the speed node holds back
    /// about 90 ms), and the estimate between updates moves with the clock instead of in 250 ms steps.
    @Test(.timeLimit(.minutes(1))) func positionFollowsTheHeardAudio() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-time-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(6, albums: ["A"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.play(items)
        try await Task.sleep(for: .seconds(1.5))

        let deck = player.deck
        #expect(deck.latency > 0.05)
        let rendered = try #require(deck.player.currentTime)
        #expect(rendered - player.currentTime > deck.latency - 0.3)

        var samples: [(Date, TimeInterval)] = []
        for _ in 0..<20 {
            samples.append((.now, player.estimatedTime(at: .now)))
            try await Task.sleep(for: .milliseconds(50))
        }
        let steps = zip(samples, samples.dropFirst()).map { $1.1 - $0.1 }
        // Never backwards by more than a hair, never a quarter-second jump, and in step with the wall clock overall.
        #expect(steps.allSatisfy { $0 > -0.03 && $0 < 0.2 }, "\(steps)")
        let clock = samples.last!.0.timeIntervalSince(samples.first!.0)
        #expect(abs((samples.last!.1 - samples.first!.1) - clock) < 0.2)
        player.stop()
    }

    /// A queue taken over from another device starts where it was there, once the song plays (a seek sent at once
    /// would be lost while the decoder starts).
    @Test(.timeLimit(.minutes(1))) func startsAtAPosition() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-start-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(10, albums: ["A"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.play(items, position: 6)
        try await Task.sleep(for: .seconds(1))
        #expect(player.currentTime > 6 && player.currentTime < 8, "at \(player.currentTime) s")
        player.stop()
    }

    @Test(.timeLimit(.minutes(1))) func playsFaster() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-rate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(3, albums: ["X"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.rate = 2
        let run = try await Self.timeline(player, items)
        let end = try #require(run.end)
        #expect(end > 1.2 && end < 2.2, "3 s at double speed stopped at \(end) s")
        player.rate = 5
        #expect(player.rate == 2)
    }

    /// Key lock cancels the pitch shift while both modes use the same sample clock.
    @Test(.timeLimit(.minutes(1))) func keyLockCompensatesPitchAtTheMatchedRate() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-keylock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(8, albums: ["X", "Y"], in: directory).enumerated().map { index, item in
            var copy = item
            copy.bpm = index == 0 ? 120 : 124
            return copy
        }
        let player = PlaybackController()
        player.volume = 0
        player.beatmatchEnabled = true
        player.crossfadeDuration = 2
        #expect(!player.keyLockEnabled) // off by default: the old turntable behaviour

        func mixOnce() async throws {
            player.play(items)
            try await Task.sleep(for: .milliseconds(400))
            player.mixNextNow()
            for _ in 0..<100 where !player.isMixing { try await Task.sleep(for: .milliseconds(50)) }
            #expect(player.isMixing)
        }

        try await mixOnce()
        var index = player.currentDeckIndex
        // Turntable: the pitch fader does the match, the time pitch stays at the speed setting.
        #expect(abs(player.deckMatchRates[index] - 120.0 / 124.0) < 0.005)
        #expect(abs(player.deckPitchCorrections[index]) < 0.001)
        player.stop()

        player.keyLockEnabled = true
        try await mixOnce()
        index = player.currentDeckIndex
        // The pitch shift is canceled in cents while the deck remains tempo matched.
        #expect(abs(player.deckMatchRates[index] - 120.0 / 124.0) < 0.005)
        #expect(abs(player.deckPitchCorrections[index] + 1200 * log2(120.0 / 124.0)) < 0.2)
        player.stop()
    }

    /// The bass swap no longer needs beatmatch, and it trades around the middle of the fade, not across the whole of it.
    @Test(.timeLimit(.minutes(1))) func bassSwapTradesAroundTheMiddleWithoutBeatmatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-bass-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(8, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.crossfadeDuration = 4
        player.beatmatchEnabled = false
        player.bassSwapEnabled = true
        player.play(items)
        try await Task.sleep(for: .milliseconds(400))
        player.mixNextNow()
        try await Self.waitForPlayback(upTo: 2) { player.isMixing }

        // Before the middle: the outgoing deck still has its low end.
        for _ in 0..<40 where player.mixProgress < 0.35 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(player.deckFadeFilterFrequencies[0].lowPass > 10_000,
                "low-pass at \(player.deckFadeFilterFrequencies[0].lowPass) Hz before the midpoint")
        // After the middle: the bass has changed hands (the trade window is ~1 s of a 4 s fade).
        for _ in 0..<80 where player.mixProgress < 0.7 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(player.mixProgress >= 0.7)
        #expect(abs(player.deckFadeFilterFrequencies[0].lowPass - 200) < 1)
        #expect(abs(player.deckFadeFilterFrequencies[1].highPass - 20) < 1)
        player.stop()
    }

    /// Turning normalization on levels both decks, not only the one playing.
    @Test(.timeLimit(.minutes(1))) func normalizationGainReachesBothDecks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-norm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(6, albums: ["X"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.play(items)
        try await Task.sleep(for: .milliseconds(400))
        #expect(player.deckGains == [0, 0]) // off: no gain on either deck
        player.normalization = .track
        #expect(abs(player.deckGains[0] - -6) < 0.01)
        #expect(abs(player.deckGains[1] - -6) < 0.01, "the deck waiting for the mix gets the gain too")
        player.stop()
    }

    /// The chosen crossfade curve drives the two decks' volumes.
    @Test(.timeLimit(.minutes(1))) func linearCrossfadeCurveDrivesBothDecks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-curve-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(6, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0.5
        player.crossfadeCurve = .linear
        player.play(items)
        try await Task.sleep(for: .milliseconds(400))
        player.setCrossfader(0.5)
        try await Self.waitForPlayback(upTo: 2) { player.isMixing }
        // Linear at the midpoint: a quarter of the volume on each deck (equal power would give ~0.354).
        #expect(abs(Double(player.deckOutputVolumes[0]) - 0.25) < 0.01)
        #expect(abs(Double(player.deckOutputVolumes[1]) - 0.25) < 0.01)
        player.stop()
    }
    /// A valid incoming file with no audio frames must not hand the queue over: the outgoing song keeps playing.
    @Test(.timeLimit(.minutes(1)))
    func scheduledMixDoesNotCommitAnIncomingDeckThatNeverRenders() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-empty-incoming-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var items = Self.gridded(try Self.tones(8, albums: ["X", "Y"], in: directory), bpm: 120, barsPerPhrase: 8)
        // A real, openable decoder that simply has nothing to decode (not a missing file).
        items[1].url = try Self.emptyWAV(in: directory)
        items[1].duration = 8
        let player = PlaybackController()
        player.volume = 0
        player.oneShotNextEnabled = true
        player.play(items)
        defer { player.stop() }
        try await Self.waitForPlayback(upTo: 3) { player.state == .playing && player.currentTime > 0.05 }

        player.next()
        let deadline = ContinuousClock.now + .seconds(8)
        while player.lastError == nil, player.queue.current?.id == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(player.queue.current?.id == 0, "the outgoing song must stay current when the incoming deck never renders")
        #expect(player.activeDeckIndex == 0)
        #expect(player.state == .playing)
        #expect(player.pendingMixStart == nil)
        #expect(!player.isMixing)
        #expect(player.lastError != nil)
    }

    /// A timed (unscheduled) handoff is addressable too: an idle-deck failure aborts it in place.
    @Test(.timeLimit(.minutes(1)))
    func unscheduledPendingHandoffAbortsWhenTheIncomingDeckFails() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-unscheduled-abort-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(3, albums: ["X", "Y"], in: directory)
        let player = PlaybackController()
        player.volume = 0
        player.oneShotNextEnabled = true
        player.play(items)
        defer { player.stop() }
        try await Self.waitForPlayback(upTo: 3) { player.state == .playing && player.currentTime > 0.05 }

        player.next()
        // No grid: the plan is timed, so the queue stays put until the incoming deck renders.
        #expect(player.pendingMixStart == nil)
        #expect(!player.isMixing && player.queue.current?.id == 0)
        let failure = NSError(domain: "nu-music-tests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "The decoder failed."])
        player.engineError(deck: player.incomingDeck, failure)

        #expect(player.queue.current?.id == 0, "an idle-deck failure must not advance the queue")
        #expect(player.activeDeckIndex == 0)
        #expect(player.state == .playing)
        #expect(!player.isMixing)
        #expect(player.lastError == "The decoder failed.")
    }

    /// Turning bit-perfect on while the matched tempo is easing back must cancel that return and clear both faders.
    @Test(.timeLimit(.minutes(1)))
    func bitPerfectCancelsTempoReturnAndClearsMatchRates() async throws {
        guard let device = OutputDevice.systemDefault else { return }
        let directory = URL.temporaryDirectory.appending(path: "nu-bp-tempo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var items = try [Self.tone(seconds: 12, sampleRate: device.sampleRate, album: "X", in: directory),
                         Self.tone(seconds: 12, sampleRate: device.sampleRate, album: "Y", in: directory)]
        items[0].bpm = 480
        items[1].bpm = 496
        for index in items.indices {
            items[index].beatPhase = 0
            items[index].beatsPerBar = 4
            items[index].barsPerPhrase = 8
            items[index].gridLocked = true
        }
        let player = PlaybackController()
        player.volume = 0
        player.oneShotNextEnabled = true
        defer {
            player.stop()
            player.bitPerfect = false
        }
        player.play(items)
        try await Task.sleep(for: .milliseconds(150))
        player.next()
        try await Self.waitForPlayback(upTo: 3) { player.isMixing }
        let matched = 480.0 / 496.0
        #expect(abs(player.currentDeckRate - matched) < 0.001)
        try await Self.waitForPlayback(upTo: 8) { !player.isMixing }
        // The one-shot mix leaves the song at the matched tempo, then eases it back toward its own.
        try await Self.waitForPlayback(upTo: 4) { player.currentDeckRate > matched + 0.005 }

        player.bitPerfect = true
        #expect(player.deckMatchRateValues.allSatisfy { $0 == nil })
        #expect(abs(player.currentDeckRate - 1) < 0.0001)
        try await Task.sleep(for: .milliseconds(250))
        #expect(player.deckMatchRateValues.allSatisfy { $0 == nil }, "a stale tempo return must not restart under bit-perfect")
        #expect(abs(player.currentDeckRate - 1) < 0.0001)
    }

    /// A ReadAhead completion keyed to the old item still belongs to the same queue entry after a metadata edit.
    @Test(.timeLimit(.minutes(1)))
    func readAheadCompletionSurvivesMetadataOnlyQueueUpdate() async throws {
        let directory = URL.temporaryDirectory.appending(path: "nu-ahead-metadata-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = try Self.tones(2, albums: ["X", "Y"], in: directory)
        ReadAhead.shared.isEnabled = true
        defer { ReadAhead.shared.isEnabled = false }
        let player = PlaybackController()
        player.volume = 0
        player.play(items)
        defer { player.stop() }

        // The background read is still running; the analysis arrives first, as it does from the scanner.
        var updated = items[1]
        updated.bpm = 128
        updated.beatPhase = 0.25
        updated.barsPerPhrase = 8
        updated.firstKick = 0.25
        player.updateAnalysis(from: updated)

        try await Self.waitForPlayback(upTo: 3) { player.hasEnqueuedNext }
        #expect(player.enqueuedNextItem?.bpm == 128)
        #expect(player.enqueuedNextItem?.hasSameIdentity(as: items[1]) == true)
    }

    @Test func playableIdentityDistinguishesDifferentQueueEntries() {
        let base = PlayableItem(id: 7, url: URL(fileURLWithPath: "/unused-identity-a"), title: "A",
                                artist: "", album: "", duration: 10)
        var metadataOnly = base
        metadataOnly.title = "A (remastered)"
        metadataOnly.bpm = 128
        metadataOnly.beatPhase = 0.25
        #expect(metadataOnly.hasSameIdentity(as: base))
        var otherID = base
        otherID.id = 8
        #expect(!otherID.hasSameIdentity(as: base))
        var otherURL = base
        otherURL.url = URL(fileURLWithPath: "/unused-identity-b")
        #expect(!otherURL.hasSameIdentity(as: base))
        var otherStart = base
        otherStart.startTime = 1
        #expect(!otherStart.hasSameIdentity(as: base))
        var otherEnd = base
        otherEnd.endTime = 9
        #expect(!otherEnd.hasSameIdentity(as: base))
    }

    #if os(macOS)
    /// The device that captured the rate gets it back, not whichever output is current when bit-perfect is turned off.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NU_PYRO_OUTPUT"] != nil
        && ProcessInfo.processInfo.environment["NU_PYRO_OUTPUT_ALT"] != nil), .timeLimit(.minutes(1)))
    func bitPerfectRestoresTheOriginalDeviceSampleRateAfterOutputChange() async throws {
        let originalText = try #require(ProcessInfo.processInfo.environment["NU_PYRO_OUTPUT"])
        let replacementText = try #require(ProcessInfo.processInfo.environment["NU_PYRO_OUTPUT_ALT"])
        let originalID = try #require(UInt32(originalText))
        let replacementID = try #require(UInt32(replacementText))
        let original = OutputDevice(id: originalID)
        let replacement = OutputDevice(id: replacementID)
        try #require(original.id != replacement.id, "The two output devices must be different.")
        let savedOriginalRate = original.sampleRate
        let savedReplacementRate = replacement.sampleRate
        defer {
            _ = original.switchTo(sampleRate: savedOriginalRate)
            _ = replacement.switchTo(sampleRate: savedReplacementRate)
        }
        let captureRate = original.supports(sampleRate: 44_100) ? 44_100 : original.sampleRate
        let replacementRate = replacement.supports(sampleRate: 48_000) ? 48_000 : replacement.sampleRate
        guard abs(captureRate - replacementRate) >= 1 else { return }
        try #require(original.switchTo(sampleRate: captureRate))
        try #require(replacement.switchTo(sampleRate: replacementRate))

        let player = PlaybackController()
        try player.routeOutput(to: original)
        defer {
            player.stop()
            player.bitPerfect = false
        }
        player.bitPerfect = true
        #expect(player.bitPerfectOriginalDeviceID == original.id)
        try player.routeOutput(to: replacement)

        player.bitPerfect = false
        try await Task.sleep(for: .milliseconds(600))
        #expect(abs(original.sampleRate - captureRate) < 1)
        #expect(abs(replacement.sampleRate - replacementRate) < 1,
                "the current output must not receive the original device's rate")
    }
    #endif
}

/// Loudness measurement (EBU R128) against known levels.
struct LoudnessTests {
    @Test func measuresSineWavesAtKnownLevels() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-lufs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        func tone(_ name: String, amplitude: Float, seconds: Double = 5) throws -> URL {
            let url = directory.appendingPathComponent(name)
            let frames = AVAudioFrameCount(48_000 * seconds)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            for channel in 0..<2 {
                for i in 0..<Int(frames) { buffer.floatChannelData![channel][i] = amplitude * sin(2 * .pi * 997 * Float(i) / 48_000) }
            }
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
            return url
        }
        // BS.1770: a full scale 997 Hz sine on both channels of a stereo file measures 0 LUFS (-3.01 per channel).
        let full = try #require(try LoudnessMeter.measure(url: tone("full.wav", amplitude: 1)))
        #expect(abs(full - 0) < 0.3, "full scale measured \(full) LUFS")
        let quiet = try #require(try LoudnessMeter.measure(url: tone("quiet.wav", amplitude: 0.1)))
        #expect(abs(quiet - -20) < 0.3, "-20 dBFS measured \(quiet) LUFS")
        #expect(abs(LoudnessMeter.gain(forLoudness: quiet) - 2) < 0.3)
        // A region of the file (cue tracks): the same level.
        let region = try #require(try LoudnessMeter.measure(url: tone("region.wav", amplitude: 0.1), start: 1, end: 3))
        #expect(abs(region - -20) < 0.3)
        // The file's contents already in memory (read ahead for playback): the same level.
        let quietURL = directory.appendingPathComponent("quiet.wav")
        let inMemory = try #require(try LoudnessMeter.measure(url: quietURL, data: Data(contentsOf: quietURL)))
        #expect(abs(inMemory - quiet) < 0.01)
        // Silence has no loudness.
        #expect(try LoudnessMeter.measure(url: tone("silent.wav", amplitude: 0)) == nil)
    }
}

#if os(macOS)
import CoreAudio

@MainActor
@Suite(.serialized)
struct OutputDeviceTests {
    @Test func enumeratesCoreAudioOutputsWithUniqueNonEmptyIdentities() throws {
        let outputs = OutputDevice.outputs
        try #require(!outputs.isEmpty, "This Mac must expose at least one Core Audio output.")
        #expect(Set(outputs.map(\.id)).count == outputs.count)
        #expect(outputs.allSatisfy { !$0.identity.isEmpty })
        #expect(Set(outputs.map(\.identity)).count == outputs.count)
        #expect(outputs.contains { $0.id == OutputDevice.systemDefault?.id })
        #expect(Set(outputs.map(\.id)) == Set(coreAudioOutputIDs()))
    }

    /// Independent Core Audio query: the app must not filter any output (BlackHole included).
    private func coreAudioOutputIDs() -> [AudioObjectID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &devicesAddress, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &devicesAddress, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { id in
            var streamsAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamsSize: UInt32 = 0
            return AudioObjectGetPropertyDataSize(id, &streamsAddress, 0, nil, &streamsSize) == noErr && streamsSize > 0
        }
    }

    @Test func resolvesNamesCaseSensitively() throws {
        let outputs = OutputDevice.outputs
        let preferred = try #require(outputs.first {
            guard let name = $0.name, !name.isEmpty else { return false }
            return name.lowercased() != name
        })
        let exactName = try #require(preferred.name)
        let lowerName = exactName.lowercased()
        let lowerMatch = outputs.first(where: { $0.name == lowerName }) ?? OutputDevice.systemDefault
        #expect(OutputDevice.resolve(named: exactName) == preferred)
        #expect(OutputDevice.resolve(named: lowerName) == lowerMatch)
    }

    @Test func resolvesIdentitiesCaseSensitively() throws {
        let outputs = OutputDevice.outputs
        let preferred = try #require(outputs.first { $0.identity.lowercased() != $0.identity })
        let lowerIdentity = preferred.identity.lowercased()
        let lowerMatch = outputs.first(where: { $0.identity == lowerIdentity }) ?? OutputDevice.systemDefault
        #expect(OutputDevice.resolve(identity: preferred.identity) == preferred)
        #expect(OutputDevice.resolve(identity: lowerIdentity) == lowerMatch)
        #expect(OutputDevice.resolve(identity: nil) == OutputDevice.systemDefault)
    }

    @Test func identityFallsBackToTheNumericObjectID() {
        let device = OutputDevice(id: UInt32.max)
        #expect(device.identity == String(UInt32.max))
        #expect(!device.identity.isEmpty)
    }

    @Test func labelsDisambiguateDuplicateNamesAndNameUnnamedOutputs() {
        #expect(OutputDevice.label(name: "Speaker", identity: "uid-a", occurrenceCount: 1) == "Speaker")
        #expect(OutputDevice.label(name: "Speaker", identity: "uid-a", occurrenceCount: 2) == "Speaker (uid-a)")
        #expect(OutputDevice.label(name: nil, identity: "uid-b", occurrenceCount: 1) == "Unnamed Output")
        #expect(OutputDevice.label(name: "", identity: "uid-b", occurrenceCount: 1) == "Unnamed Output")
        #expect(OutputDevice.label(name: nil, identity: "uid-b", occurrenceCount: 2) == "Unnamed Output (uid-b)")
    }

    @Test(.enabled(if: OutputDevice.outputs.contains { $0.name == "Model 12" }))
    func resolvesModel12AsTheInitialPreferredOutput() throws {
        let model12 = try #require(OutputDevice.outputs.first { $0.name == "Model 12" })
        #expect(OutputDevice.resolve(named: "Model 12") == model12)
    }

    @Test func missingPreferredOutputFallsBackToTheSystemDefault() {
        let missing = "nu-music missing output \(UUID().uuidString)"
        #expect(OutputDevice.resolve(named: missing) == OutputDevice.systemDefault)
        #expect(OutputDevice.resolve(named: nil) == OutputDevice.systemDefault)
        #expect(OutputDevice.resolve(identity: missing) == OutputDevice.systemDefault)
        #expect(OutputDevice.resolve(identity: nil) == OutputDevice.systemDefault)
    }

    @Test(.enabled(if: OutputDevice.outputs.count >= 2))
    func selectingAnotherOutputRoutesBothDecksAndNilSelectsSystemDefault() throws {
        let outputs = OutputDevice.outputs
        let first = try #require(outputs.first)
        let second = try #require(outputs.first { $0.id != first.id })
        let systemDefaultID = OutputDevice.systemDefault?.id
        let player = PlaybackController()
        defer { player.releaseOutputDevice() }

        // Explicit routing remains available to tests and other library callers.
        try player.routeOutput(to: first)
        #expect(player.outputDeviceIDs == [first.id, first.id])

        #expect(player.selectOutputDevice(second))
        #expect(player.outputDeviceIDs == [second.id, second.id])

        #expect(player.selectOutputDevice(nil))
        let defaultID = try #require(systemDefaultID)
        #expect(player.outputDeviceIDs == [defaultID, defaultID])
        #expect(OutputDevice.systemDefault?.id == systemDefaultID)
    }

    @Test(.enabled(if: OutputDevice.outputs.count >= 2))
    func bitPerfectRejectsOutputChangesUntilTurnedOff() throws {
        let outputs = OutputDevice.outputs
        let first = try #require(outputs.first)
        let second = try #require(outputs.first { $0.id != first.id })
        let player = PlaybackController()
        try player.routeOutput(to: first)
        defer {
            player.bitPerfect = false
            player.releaseOutputDevice()
        }

        player.bitPerfect = true
        #expect(!player.selectOutputDevice(second))
        #expect(player.outputDeviceIDs == [first.id, first.id])
        #expect(player.lastError?.contains("Turn off bit-perfect") == true)

        player.bitPerfect = false
        #expect(player.selectOutputDevice(second))
        #expect(player.outputDeviceIDs == [second.id, second.id])
    }

}

struct OutputFormatTests {
    private func format(_ channels: UInt32, _ rate: Double, _ bits: UInt32, float: Bool = false) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                    mFormatFlags: float ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger,
                                    mBytesPerPacket: 0, mFramesPerPacket: 1, mBytesPerFrame: 0, mChannelsPerFrame: channels,
                                    mBitsPerChannel: bits, mReserved: 0)
    }

    @Test func keepsStereoWhenSwitchingRates() throws {
        // A USB speaker offering mono and stereo at each rate, mono listed first.
        let formats = [format(1, 48_000, 16), format(2, 48_000, 16), format(1, 32_000, 16), format(2, 32_000, 16)]
        let best = try #require(OutputDevice.bestPhysicalFormat(formats, rate: 32_000, channels: 2))
        #expect(best.mChannelsPerFrame == 2 && best.mSampleRate == 32_000)
        // A device already left in mono is put back in stereo.
        #expect(OutputDevice.bestPhysicalFormat(formats, rate: 48_000, channels: 1)?.mChannelsPerFrame == 2)
    }

    @Test func prefersDeepIntegerFormatsAtTheChannelCount() {
        let formats = [format(2, 96_000, 32, float: true), format(2, 96_000, 16), format(2, 96_000, 24),
                       format(8, 96_000, 32), format(2, 44_100, 32)]
        let best = OutputDevice.bestPhysicalFormat(formats, rate: 96_000, channels: 2)
        #expect(best?.mChannelsPerFrame == 2 && best?.mBitsPerChannel == 24 && best?.mFormatFlags == kAudioFormatFlagIsSignedInteger)
        // Only mono at that rate: mono rather than nothing.
        #expect(OutputDevice.bestPhysicalFormat([format(1, 32_000, 16)], rate: 32_000, channels: 2)?.mChannelsPerFrame == 1)
    }
}
#endif
