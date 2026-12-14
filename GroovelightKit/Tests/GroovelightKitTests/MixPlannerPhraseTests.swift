import Foundation
import Testing
@testable import BeatKit

/// Mixes planned on the last 16 or 32 bars of the outgoing song, with the incoming song entering on its
/// own first downbeat so the two first bars land together.
struct MixPlannerPhraseTests {
    /// 120 BPM in 4/4: half a second a beat, 2 s a bar, 16 s an 8-bar phrase.
    static func grid(firstBeat: TimeInterval = 0.2, barsPerPhrase: Int = 8) -> BeatGrid {
        BeatGrid(bpm: 120, firstBeat: firstBeat, beatsPerBar: 4, barsPerPhrase: barsPerPhrase)
    }

    // MARK: - phraseBars

    @Test func phraseBarsSnapsToWholePhrases() {
        let eight = Self.grid() // 8-bar phrases
        #expect(MixPlanner.phraseBars(for: eight, preferred: 8) == 8)
        #expect(MixPlanner.phraseBars(for: eight, preferred: 16) == 16)
        #expect(MixPlanner.phraseBars(for: eight, preferred: 32) == 32)
    }

    @Test func aLongerSongPhraseWins() {
        let sixteen = Self.grid(barsPerPhrase: 16)
        #expect(MixPlanner.phraseBars(for: sixteen, preferred: 8) == 16)
        #expect(MixPlanner.phraseBars(for: sixteen, preferred: 16) == 16)
        #expect(MixPlanner.phraseBars(for: sixteen, preferred: 32) == 32)
    }

    @Test func anOddPhraseRoundsUpToWholePhrases() {
        let six = Self.grid(barsPerPhrase: 6) // 16 bars is not a phrase boundary on a 6-bar song, 18 is
        #expect(MixPlanner.phraseBars(for: six, preferred: 16) == 18)
        #expect(MixPlanner.phraseBars(for: six, preferred: 32) == 36)
        #expect(MixPlanner.phraseBars(for: six, preferred: 6) == 6)
        #expect(MixPlanner.phraseBars(for: six, preferred: 4) == 6)
    }

    @Test func phraseBarsIsNeverLessThanOne() {
        #expect(MixPlanner.phraseBars(for: Self.grid(), preferred: 0) == 8)
        #expect(MixPlanner.phraseBars(for: Self.grid(barsPerPhrase: 1), preferred: 0) == 1)
        #expect(MixPlanner.phraseBars(for: Self.grid(barsPerPhrase: 1), preferred: -5) == 1)
    }

    /// The real numbers: at 120 BPM a 16-bar phrase is 32 seconds.
    @Test func sixteenBarsAt120IsThirtyTwoSeconds() {
        let grid = Self.grid()
        let bars = MixPlanner.phraseBars(for: grid, preferred: 16)
        #expect(bars == 16)
        #expect(abs(grid.secondsPerBar - 2) < 1e-9)
        #expect(abs(Double(bars) * grid.secondsPerBar - 32) < 1e-9)
        #expect(abs(Double(MixPlanner.phraseBars(for: grid, preferred: 32)) * grid.secondsPerBar - 64) < 1e-9)
    }

    // MARK: - planPhrase

    @Test func planPhraseSpansTheLastWholePhrase() throws {
        let outgoing = Self.grid() // a bar every 2 s from 0.2 s
        let incoming = BeatGrid(bpm: 126, firstBeat: 0.1)
        let plan = try #require(MixPlanner.planPhrase(outgoing: outgoing, incoming: incoming,
                                                      at: 10, duration: 200, phraseBars: 16))
        // 16 bars is 32 s: the last phrase that ends by 200 s runs 160.2 s ... 192.2 s.
        #expect(abs(plan.crossfadeStart - 160.2) < 1e-9)
        #expect(abs(plan.crossfadeDuration - 32) < 1e-9)
        #expect(plan.crossfadeStart >= 10)
        #expect(plan.crossfadeStart + plan.crossfadeDuration <= 200 + 1e-9)
        // The phrase after it would end at 224.2 s, so this really is the last one that fits.
        #expect(plan.crossfadeStart + 2 * plan.crossfadeDuration > 200)
        #expect(plan.phraseBeats == 64)
        #expect(plan.bassSwapProgress == 0.5)
        #expect(abs(plan.tempoRatio - 120.0 / 126) < 1e-9)
        // It starts on one of the song's own phrase boundaries.
        let phrases = (plan.crossfadeStart - outgoing.firstBeat) / outgoing.secondsPerPhrase
        #expect(abs(phrases - phrases.rounded()) < 1e-9)
    }

    @Test func planPhraseLandsTheIncomingFirstBarOnTheOutgoingOne() throws {
        let outgoing = Self.grid()
        let incoming = BeatGrid(bpm: 126, firstBeat: 0.1)
        let plan = try #require(MixPlanner.planPhrase(outgoing: outgoing, incoming: incoming,
                                                      at: 10, duration: 200, phraseBars: 16))
        // The incoming song starts on its own first downbeat, and both first bars begin together.
        #expect(abs(plan.incomingStart - 0.1) < 1e-9)
        #expect(incoming.isOnBeat(plan.incomingStart, tolerance: 1e-9))
        #expect(outgoing.isOnBeat(plan.crossfadeStart, tolerance: 1e-9))
        let incomingBeat = incoming.secondsPerBeat / plan.tempoRatio
        #expect(abs(incomingBeat - outgoing.secondsPerBeat) < 1e-6)
    }

    /// A song whose first beat is at exactly 0 must still start on its own first downbeat.
    @Test func incomingStartingAtZeroStartsAtZero() throws {
        let outgoing = Self.grid()
        let incoming = BeatGrid(bpm: 120, firstBeat: 0, beatsPerBar: 4, barsPerPhrase: 8)
        let plan = try #require(MixPlanner.planPhrase(outgoing: outgoing, incoming: incoming,
                                                      at: 0, duration: 200, phraseBars: 16))
        #expect(plan.incomingStart == 0)
    }

    @Test func thirtyTwoBarsIsTwoPhrases() throws {
        let outgoing = Self.grid()
        let plan = try #require(MixPlanner.planPhrase(outgoing: outgoing, incoming: outgoing,
                                                      at: 0, duration: 300, phraseBars: 32))
        #expect(abs(plan.crossfadeDuration - 64) < 1e-9)
        #expect(plan.phraseBeats == 128)
        // The last 64 s phrase that ends by 300 s runs 192.2 s ... 256.2 s.
        #expect(abs(plan.crossfadeStart - 192.2) < 1e-9)
    }

    @Test func theMixStartsOnARealPhraseBoundaryOfAnOddSong() throws {
        let outgoing = Self.grid(barsPerPhrase: 6)
        let bars = MixPlanner.phraseBars(for: outgoing, preferred: 16) // 18 bars: three 6-bar phrases
        #expect(bars == 18)
        let plan = try #require(MixPlanner.planPhrase(outgoing: outgoing, incoming: outgoing,
                                                      at: 0, duration: 120, phraseBars: bars))
        let phrases = (plan.crossfadeStart - outgoing.firstBeat) / outgoing.secondsPerPhrase
        #expect(abs(phrases - phrases.rounded()) < 1e-9)
        #expect(abs(plan.crossfadeDuration - 36) < 1e-9)
    }

    @Test func planPhraseIsNilWhenTheSongIsShorterThanThePhrase() {
        let outgoing = Self.grid()
        #expect(MixPlanner.planPhrase(outgoing: outgoing, incoming: outgoing, at: 0, duration: 20, phraseBars: 16) == nil)
        #expect(MixPlanner.planPhrase(outgoing: outgoing, incoming: outgoing, at: 0, duration: 31, phraseBars: 16) == nil)
        // Exactly one phrase long: it fits.
        #expect(MixPlanner.planPhrase(outgoing: outgoing, incoming: outgoing, at: 0, duration: 32.2, phraseBars: 16) != nil)
    }

    @Test func planPhraseIsNilWhenThePlayheadIsPastTheLastUsableBoundary() {
        let outgoing = Self.grid() // the last 16-bar phrase that fits in 200 s starts at 160.2 s
        #expect(MixPlanner.planPhrase(outgoing: outgoing, incoming: outgoing, at: 190, duration: 200, phraseBars: 16) == nil)
        #expect(MixPlanner.planPhrase(outgoing: outgoing, incoming: outgoing, at: 161, duration: 200, phraseBars: 16) == nil)
        // Exactly on that boundary still plans, and so does anything before it.
        #expect(MixPlanner.planPhrase(outgoing: outgoing, incoming: outgoing, at: 160.2, duration: 200, phraseBars: 16) != nil)
        #expect(MixPlanner.planPhrase(outgoing: outgoing, incoming: outgoing, at: 0, duration: 200, phraseBars: 16) != nil)
    }

    @Test func firstFrameIsAnInclusiveCueForEveryPlanner() {
        let grid = BeatGrid(bpm: 120, firstBeat: 0)
        #expect(MixPlanner.plan(outgoing: grid, incoming: grid, at: 1, crossfade: 8).incomingStart == 0)
        #expect(MixPlanner.planFinalPhrase(outgoing: grid, incoming: grid, at: 0,
                                           duration: 150, crossfade: 16).incomingStart == 0)
    }

    @Test func selectedOutroRespectsDetectedPhraseOffset() throws {
        let grid = BeatGrid(bpm: 120, firstBeat: 0, barsPerPhrase: 8, phraseStartBar: 2)
        let plan = try #require(MixPlanner.planPhrase(outgoing: grid, incoming: grid,
                                                      at: 0, duration: 142, phraseBars: 16))
        #expect(plan.crossfadeStart == 100)
        #expect(plan.incomingStart == 4)
    }

    // MARK: - nextPhraseStart

    @Test func nextPhraseStartPrefersThePhraseBoundary() throws {
        let grid = Self.grid() // a bar every 2 s, a phrase every 16 s, both from 0.2 s
        // At 20 s (inside bar 10) the next phrase boundary is 32.2 s: 12.2 s and 6 whole bars away.
        let next = try #require(MixPlanner.nextPhraseStart(outgoing: grid, at: 20, maxWait: 20))
        #expect(abs(next.start - 32.2) < 1e-9)
        #expect(next.bars == 6)
        // Waiting exactly that long is still allowed.
        let exact = try #require(MixPlanner.nextPhraseStart(outgoing: grid, at: 20, maxWait: 12.2))
        #expect(abs(exact.start - 32.2) < 1e-9)
    }

    @Test func nextPhraseStartFallsBackToTheBar() throws {
        let grid = Self.grid()
        // 12.2 s to the phrase is too long a wait, so the next bar boundary (20.2 s) is used instead.
        let next = try #require(MixPlanner.nextPhraseStart(outgoing: grid, at: 20, maxWait: 5))
        #expect(abs(next.start - 20.2) < 1e-9)
        #expect(next.bars == 0) // less than a whole bar away
    }

    @Test func nextPhraseStartIsNilWhenEvenABarIsTooFar() {
        let grid = Self.grid()
        #expect(MixPlanner.nextPhraseStart(outgoing: grid, at: 20, maxWait: 0.1) == nil)
        #expect(MixPlanner.nextPhraseStart(outgoing: grid, at: 20, maxWait: 0) == nil)
    }

    @Test func nextPhraseStartOnABoundaryIsImmediate() throws {
        let grid = Self.grid()
        let onPhrase = try #require(MixPlanner.nextPhraseStart(outgoing: grid, at: 32.2, maxWait: 0))
        #expect(abs(onPhrase.start - 32.2) < 1e-9)
        #expect(onPhrase.bars == 0)
    }

    // MARK: - BeatGrid boundaries

    @Test func boundariesAtOrAfter() {
        let grid = Self.grid()
        #expect(abs(grid.barBoundary(atOrAfter: 0) - 0.2) < 1e-9)
        #expect(abs(grid.barBoundary(atOrAfter: 0.2) - 0.2) < 1e-9) // already on one
        #expect(abs(grid.barBoundary(atOrAfter: 1) - 2.2) < 1e-9)
        #expect(abs(grid.nextBar(after: 0.2) - 2.2) < 1e-9)
        #expect(abs(grid.phraseBoundary(atOrAfter: 0) - 0.2) < 1e-9)
        #expect(abs(grid.phraseBoundary(atOrAfter: 0.2) - 0.2) < 1e-9) // at or after, unlike nextPhrase(after:)
        #expect(abs(grid.phraseBoundary(atOrAfter: 5) - 16.2) < 1e-9)
        #expect(grid.barIndex(at: 20) == 9)
        #expect(grid.bars(from: 20, to: 16) == 6)
    }

    // MARK: - Stretch and pitch mode

    @Test func stretchDefaultsToSixPercentWithAWideOption() {
        #expect(MixPlanner.maxStretch == 0.06)
        #expect(MixPlanner.wideStretch == 0.16)
        // 128 against 100 wants 1.28: clamped to the default 6%...
        #expect(abs(MixPlanner.tempoRatio(outgoing: 128, incoming: 100) - 1.06) < 1e-9)
        // ...or to the wide 16% when the caller opts in.
        #expect(abs(MixPlanner.tempoRatio(outgoing: 128, incoming: 100,
                                          maxStretch: MixPlanner.wideStretch) - 1.16) < 1e-9)
    }

    @Test func pitchModeDefaultsToTurntableAndCanBeKeyLocked() throws {
        let outgoing = Self.grid()
        let incoming = BeatGrid(bpm: 126, firstBeat: 0.1)
        let plain = try #require(MixPlanner.planPhrase(outgoing: outgoing, incoming: incoming,
                                                      at: 0, duration: 200, phraseBars: 16))
        #expect(plain.pitchMode == .turntable)
        #expect(!plain.keyLock)

        let locked = try #require(MixPlanner.planPhrase(outgoing: outgoing, incoming: incoming,
                                                        at: 0, duration: 200, phraseBars: 16,
                                                        pitchMode: .keyLock))
        #expect(locked.pitchMode == .keyLock)
        #expect(locked.keyLock)
    }

    @Test func pitchModeAlsoTravelsThroughPlanAndFinalPhrase() {
        let outgoing = Self.grid()
        let incoming = BeatGrid(bpm: 126, firstBeat: 0.1)
        #expect(MixPlanner.plan(outgoing: outgoing, incoming: incoming, at: 10,
                                crossfade: 20, pitchMode: .keyLock).keyLock)
        #expect(MixPlanner.planFinalPhrase(outgoing: outgoing, incoming: incoming, at: 170,
                                           duration: 200, crossfade: 8, pitchMode: .keyLock).keyLock)
    }

    // MARK: - Drift-corrected tempo matching

    @Test func driftCorrectionKeepsTheRateWhenBothSongsAreSteady() {
        let rate = MixPlanner.driftCorrectedRate(outgoingPeriod: 0.48, outgoingLastResidual: 0,
                                                 incomingPeriod: 0.48, incomingLastResidual: 0,
                                                 outgoingRate: 1, beatCount: 128)
        #expect(rate == 1)
    }

    @Test func driftCorrectionTracksASlowOutgoingEnd() {
        // The outgoing ends 10 ms late (it drifts slower), the incoming is steady: the incoming must slow down too.
        let rate = MixPlanner.driftCorrectedRate(outgoingPeriod: 0.48, outgoingLastResidual: 0.010,
                                                 incomingPeriod: 0.48, incomingLastResidual: 0,
                                                 outgoingRate: 1, beatCount: 128)
        let corrected = try? #require(rate)
        #expect(corrected != nil)
        #expect(corrected! < 1)
        // After correction the two spans over the overlap agree.
        let beats = 127.0
        let outgoingSpan = 0.48 * beats + 0.010
        let incomingSpan = 0.48 * beats + 0
        #expect(abs(outgoingSpan - incomingSpan / corrected!) < 1e-12)
    }

    @Test func driftCorrectionRefusesAnImplausibleStretch() {
        let rate = MixPlanner.driftCorrectedRate(outgoingPeriod: 0.48, outgoingLastResidual: 1.0,
                                                 incomingPeriod: 0.48, incomingLastResidual: -1.0,
                                                 outgoingRate: 1, beatCount: 128)
        #expect(rate == nil)
    }
}
