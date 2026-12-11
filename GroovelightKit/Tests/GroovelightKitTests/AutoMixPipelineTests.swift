import BeatKit
import Foundation
import GRDB
import Testing
@testable import LibraryKit
@testable import PlayerCore

/// The auto-mix pipeline end to end, the way the app runs it: a library of measured songs, the auto-DJ's pick,
/// the phrase-aligned plan, and the player blending the two songs through the crossfader.
@MainActor
@Suite(.serialized)
struct AutoMixPipelineTests {
    @Test(.timeLimit(.minutes(2))) func pickedSongIsPlannedOnThePhraseAndBlendedByTheCrossfader() async throws {
        // 1. A small library of measured songs: 120 to 125 BPM, one key, one genre.
        let database = try LibraryDatabaseTests.seeded()
        let ids = try await database.trackLocations().map(\.id)
        try await database.writer.write { db in
            for (index, id) in ids.enumerated() {
                try db.execute(sql: "UPDATE track SET bpm = ?, genre = ?, keyTonic = ?, keyMinor = ? WHERE id = ?",
                               arguments: [120 + index, "House", 9, true, id])
            }
        }
        let current = AutoMixCandidate(id: ids[0], bpm: 120, key: MusicalKey(tonic: 9, isMinor: true), genre: "House")

        // 2. The auto-DJ picks a song that is a small step away, never the song playing.
        let candidates = try database.autoMixCandidates(currentBPM: current.bpm, excluding: [current.id], limit: 50)
        #expect(!candidates.isEmpty)
        let pick = try #require(AutoMixPicker.pick(from: candidates, current: current, recentArtist: nil, genreChangesInLastSongs: 0))
        #expect(pick.id != current.id)
        #expect(abs(log(pick.bpm / current.bpm)) <= log(1 + MixPlanner.maxStretch) + 1e-9)

        // 3. The mix spans the last whole phrase and starts the incoming song on its first beat.
        let outgoing = BeatGrid(bpm: current.bpm, firstBeat: 0, beatsPerBar: 4, barsPerPhrase: 8)
        let incoming = BeatGrid(bpm: pick.bpm, firstBeat: 0.4, beatsPerBar: 4, barsPerPhrase: 8)
        let bars = MixPlanner.phraseBars(for: outgoing, preferred: 16)
        #expect(bars == 16)
        let plan = try #require(MixPlanner.planPhrase(outgoing: outgoing, incoming: incoming, at: 0, duration: 40, phraseBars: bars))
        #expect(abs(plan.crossfadeDuration - Double(bars) * outgoing.secondsPerBar) < 1e-9)
        #expect(plan.incomingStart == incoming.firstBeat)
        #expect(abs(plan.tempoRatio - current.bpm / pick.bpm) < 1e-9)

        // 4. The player runs it: Next waits for the phrase boundary, then the crossfader blends the two songs
        //    and the volume reaches both decks.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-pipeline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = PlaybackTests.gridded(try PlaybackTests.tones(8, albums: ["X", "Y"], in: directory), bpm: 120, barsPerPhrase: 1)
        let player = PlaybackController()
        player.volume = 0.2
        player.beatmatchEnabled = true
        player.isAutomixing = true
        player.mixPhraseBars = 16
        player.play(items)
        try await Task.sleep(for: .milliseconds(400))

        player.next()
        #expect(!player.isMixing)
        #expect(player.pendingMixStart != nil)
        for _ in 0..<80 where !player.isMixing { try await Task.sleep(for: .milliseconds(50)) }
        #expect(player.isMixing)
        #expect(player.queue.current?.id == 1)

        player.setCrossfader(0.5)
        #expect(player.isManualMix)
        let a = Double(player.deckOutputVolumes[0]), b = Double(player.deckOutputVolumes[1])
        #expect(abs(a * a + b * b - 0.04) < 0.002)
        player.volume = 0.1
        let c = Double(player.deckOutputVolumes[0]), d = Double(player.deckOutputVolumes[1])
        #expect(abs(c * c + d * d - 0.01) < 0.001)
        player.stop()
    }

    /// A song whose tempo is far away is never picked, however many candidates there are.
    @Test func thePickerNeverJumps() throws {
        let current = AutoMixCandidate(id: 1, bpm: 120, key: MusicalKey(tonic: 9, isMinor: true), genre: "House")
        let near = AutoMixCandidate(id: 2, bpm: 123, key: MusicalKey(tonic: 9, isMinor: true), genre: "House")
        let far = AutoMixCandidate(id: 3, bpm: 174, key: MusicalKey(tonic: 9, isMinor: true), genre: "House")
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<20 {
            let pick = AutoMixPicker.pick(from: [near, far], current: current, recentArtist: nil,
                                          genreChangesInLastSongs: 0, using: &generator)
            #expect(pick?.id == near.id)
        }
    }
}
