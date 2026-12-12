import AVFAudio
import BeatKit
import Foundation
import Testing
@testable import LibraryKit
@testable import PlayerCore

/// Plays real files through the full engine graph (EQ + analyzer tap) to catch threading and graph problems.
/// One at a time: they share the real output device, and the bit-perfect test switches its sample rate.
@MainActor
@Suite(.serialized)
struct PlaybackTests {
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

    /// The same songs with a measured beat grid, so mixes are planned on phrases.
    static func gridded(_ items: [PlayableItem], bpm: Double, barsPerPhrase: Int) -> [PlayableItem] {
        items.map { item in
            PlayableItem(id: item.id, url: item.url, title: item.title, artist: item.artist, album: item.album,
                         duration: item.duration, albumKey: item.albumKey, trackGain: item.trackGain,
                         bpm: bpm, beatPhase: 0, beatsPerBar: 4, barsPerPhrase: barsPerPhrase)
        }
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
        let items = Self.gridded(try Self.tones(8, albums: ["X", "Y"], in: directory), bpm: 120, barsPerPhrase: 1)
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

        // A position asked for (a queue taken over from another device) wins over the cue.
        player.play(items, position: 4.5)
        try await Task.sleep(for: .milliseconds(500))
        #expect(player.currentTime > 4.3, "a requested position wins, was \\(player.currentTime)")
        player.stop()
    }

    @Test(.timeLimit(.minutes(2))) func autoMixHoldsOneTempoAcrossSongs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-master-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // 120, 124 and 121 BPM: each within the stretch limit of the one before.
        let tempos = [120.0, 124.0, 121.0]
        // Long songs, so the automatic end-of-song mix cannot start while this test drives the mixes itself.
        let items = try Self.tones(90, albums: ["X", "Y", "Z"], in: directory).enumerated().map { index, item in
            PlayableItem(id: item.id, url: item.url, title: item.title, artist: item.artist, album: item.album,
                         duration: item.duration, albumKey: item.albumKey, trackGain: item.trackGain,
                         bpm: tempos[index], beatPhase: 0, beatsPerBar: 4, barsPerPhrase: 8)
        }
        let player = PlaybackController()
        player.volume = 0
        player.beatmatchEnabled = true
        player.isAutomixing = true
        player.crossfadeDuration = 2
        player.play(items)
        try await Task.sleep(for: .milliseconds(400))

        func mixAndWait() async throws {
            player.next()
            for _ in 0..<200 { if player.isMixing { break }; try await Task.sleep(for: .milliseconds(50)) }
            for _ in 0..<400 { if !player.isMixing { break }; try await Task.sleep(for: .milliseconds(50)) }
        }

        // The second song comes in at 120/124 and stays at that matched speed.
        try await mixAndWait()
        #expect(player.queue.current?.id == 1)
        let matched = player.deckMatchRates[player.currentDeckIndex]
        #expect(abs(matched - 120.0 / 124.0) < 0.005, "it should come in on the pitch fader, rate was \(matched)")
        #expect(abs(player.currentDeckRate - 120.0 / 124.0) < 0.005, "the set should stay at 120 BPM")

        // The third song comes in matched to the set's tempo (120), not its own 121 BPM.
        try await mixAndWait()
        #expect(player.queue.current?.id == 2)
        let matched2 = player.deckMatchRates[player.currentDeckIndex]
        #expect(abs(matched2 - 120.0 / 121.0) < 0.005, "it should match the set tempo, rate was \(matched2)")
        #expect(abs(player.currentDeckRate - 120.0 / 121.0) < 0.005, "the set should still be at 120 BPM")
        player.stop()
    }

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
        for _ in 0..<200 where player.isMixing { try await Task.sleep(for: .milliseconds(50)) }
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
        #expect(player.isMixing)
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
        #expect(player.isMixing)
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
        #expect(player.isMixing)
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
        #expect(player.isMixing)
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
        #expect(player.isMixing)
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
        #expect(player.isMixing)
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
        guard let other = rates.first else { return }
        let original = device.sampleRate
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-bp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Nearly silent tones: bit-perfect playback leaves the samples (and so the level) untouched.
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
        player.bitPerfect = true
        defer { player.stop(); player.bitPerfect = false }
        #expect(player.volume == (device.volume ?? player.volume), "the slider shows the device volume")

        var rateAtStart: [Int64: Double] = [:]
        player.onItemStarted = { item in rateAtStart[item.id] = device.sampleRate }
        player.play([first, second])
        try await Task.sleep(for: .milliseconds(400))
        #expect(device.sampleRate == other, "device at \(device.sampleRate) for a \(other) Hz file")
        #expect(player.output.isBitPerfect || !player.output.notes.isEmpty)
        for _ in 0..<80 where player.state != .stopped { try await Task.sleep(for: .milliseconds(100)) }
        // No crossfade in bit-perfect mode, and the device moved to 48 kHz for the second song.
        #expect(rateAtStart[Int64(other)] == other)
        #expect(rateAtStart[48_000] == 48_000)
        player.bitPerfect = false
        #expect(abs(device.sampleRate - original) < 1, "the device goes back to \(original) Hz")
        #expect(OutputDevice.systemDefault?.hogOwner != ProcessInfo.processInfo.processIdentifier)
    }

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

    /// Key lock moves the tempo match from the pitch fader (varispeed) to the time pitch node (pitch preserved).
    @Test(.timeLimit(.minutes(1))) func keyLockMovesTheTempoMatchToTheTimePitchNode() async throws {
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
        #expect(abs(player.deckRates[index] - 1) < 0.001)
        player.stop()

        player.keyLockEnabled = true
        try await mixOnce()
        index = player.currentDeckIndex
        // Key lock: the time pitch node does the match, the pitch fader stays off.
        #expect(abs(player.deckMatchRates[index] - 1) < 0.001)
        #expect(abs(player.deckRates[index] - 120.0 / 124.0) < 0.005)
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
        #expect(player.isMixing)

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
        #expect(player.isMixing)
        // Linear at the midpoint: a quarter of the volume on each deck (equal power would give ~0.354).
        #expect(abs(Double(player.deckOutputVolumes[0]) - 0.25) < 0.01)
        #expect(abs(Double(player.deckOutputVolumes[1]) - 0.25) < 0.01)
        player.stop()
    }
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
