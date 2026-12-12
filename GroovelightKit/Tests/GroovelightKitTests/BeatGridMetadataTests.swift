import Foundation
import Testing
@testable import BeatKit

struct BeatKitMetadataTests {
    @Test func newFieldsHaveSensibleDefaults() {
        let grid = BeatGrid(bpm: 120, firstBeat: 0)
        #expect(grid.phraseStartBar == 0)
        #expect(grid.downbeatConfidence == nil)
        #expect(!grid.isLocked)
    }

    @Test func phraseStartOffsetMovesPhraseBoundaries() {
        // 120 BPM: 2 s bars, 8 s phrases of four bars, first phrase on bar 2 (4.5 s).
        let grid = BeatGrid(bpm: 120, firstBeat: 0.5, barsPerPhrase: 4, phraseStartBar: 2)
        #expect(abs(grid.nextPhrase(after: 0) - 4.5) < 1e-9)
        #expect(abs(grid.nextPhrase(after: 4.5) - 12.5) < 1e-9)
        #expect(grid.phraseBarIndex(atOrAfter: 0) == 2)
        #expect(grid.phraseBarIndex(atOrAfter: grid.barTime(2)) == 2)
        #expect(grid.phraseBarIndex(atOrAfter: grid.barTime(3)) == 6)
    }

    @Test func roundTripsThroughJSON() throws {
        let grid = BeatGrid(bpm: 128, firstBeat: 0.25, confidence: 0.9, beatsPerBar: 4, barsPerPhrase: 16,
                            downbeatConfidence: 0.8, phraseStartBar: 4, isLocked: true)
        let data = try JSONEncoder().encode(grid)
        #expect(try JSONDecoder().decode(BeatGrid.self, from: data) == grid)
    }

    @Test func decodesAGridSavedBeforeTheNewFields() throws {
        let old = Data(#"{"bpm":120,"firstBeat":0.5,"confidence":0.7,"beatsPerBar":4,"barsPerPhrase":8}"#.utf8)
        let grid = try JSONDecoder().decode(BeatGrid.self, from: old)
        #expect(grid.bpm == 120)
        #expect(grid.confidence == 0.7)
        #expect(grid.downbeatConfidence == nil)
        #expect(grid.phraseStartBar == 0)
        #expect(!grid.isLocked)
    }

    @Test func lockedGridSurvivesAJSONRoundTrip() throws {
        var grid = BeatGrid(bpm: 124, firstBeat: 0.3)
        grid.isLocked = true
        let decoded = try JSONDecoder().decode(BeatGrid.self, from: JSONEncoder().encode(grid))
        #expect(decoded.isLocked)
    }
}
