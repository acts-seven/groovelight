import BeatKit
import Foundation
import LibraryKit
import Testing

@MainActor
struct LegacyMixGridsTests {
    private func analysis(barsPerPhrase: Int, phraseStartBar: Int) -> AudioAnalysis {
        var result = AudioAnalysis(grid: BeatGrid(bpm: 120, firstBeat: 0.25, confidence: 0.9,
                                                  beatsPerBar: 4, barsPerPhrase: barsPerPhrase,
                                                  phraseStartBar: phraseStartBar),
                                   key: nil)
        result.phraseOriginKnown = true
        return result
    }

    @Test func legacyGridValidationPreservesMeasuredPhraseMetadata() {
        // A measured 16-bar phrase is not replaced by a new 32-bar guess, and its origin stays put.
        let measured16 = LegacyMixGrids.mergedPhraseMetadata(
            measuredBarsPerPhrase: 16, measuredPhraseStartBar: 2,
            analysis: analysis(barsPerPhrase: 32, phraseStartBar: 7))
        #expect(measured16.barsPerPhrase == 16)
        #expect(measured16.phraseStartBar == 2)

        // The same measured phrase length keeps the new origin.
        let existing8 = LegacyMixGrids.mergedPhraseMetadata(
            measuredBarsPerPhrase: 8, measuredPhraseStartBar: 3,
            analysis: analysis(barsPerPhrase: 8, phraseStartBar: 1))
        #expect(existing8.barsPerPhrase == 8)
        #expect(existing8.phraseStartBar == 1)

        // A legacy row with no measured phrase takes the analysis as a whole.
        let unmeasured = LegacyMixGrids.mergedPhraseMetadata(
            measuredBarsPerPhrase: nil, measuredPhraseStartBar: nil,
            analysis: analysis(barsPerPhrase: 16, phraseStartBar: 5))
        #expect(unmeasured.barsPerPhrase == 16)
        #expect(unmeasured.phraseStartBar == 5)
    }
}
