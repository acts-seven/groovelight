import Foundation

/// What a tempo match does to the incoming song's pitch.
public enum PitchMode: Sendable, Equatable {
    /// Preserve the pitch while the tempo changes (key lock), so a harmonic mix stays in key.
    case keyLock
    /// Let the pitch follow the speed, like a turntable.
    case turntable
}

/// A planned, beat-matched transition from one song to the next.
public struct MixPlan: Sendable, Equatable {
    /// Playback rate to give the incoming song so its beat matches the outgoing one (1 = same tempo).
    /// Above 1 speeds the incoming song up; the crossfaded song's beat period becomes its own divided by this.
    public var tempoRatio: Double
    /// Time in the outgoing song where the crossfade starts (a phrase boundary).
    public var crossfadeStart: TimeInterval
    /// Where in the incoming song to start playing (its first phrase boundary).
    public var incomingStart: TimeInterval
    /// Length of the crossfade in seconds.
    public var crossfadeDuration: TimeInterval
    /// How many beats long the aligned mix is (8 bars of 4/4 = 32 beats).
    public var phraseBeats: Int
    /// Fade progress 0...1 at which the bass swaps (the classic DJ move).
    public var bassSwapProgress: Double
    /// Whether the tempo match preserves the incoming song's pitch (key lock) or moves it with the speed.
    public var pitchMode: PitchMode = .turntable

    /// True when the tempo match preserves the incoming song's pitch.
    public var keyLock: Bool { pitchMode == .keyLock }
}

/// Plans beat-matched mixes: octave-correct tempo matching, phrase-aligned starts, and stretch limits.
public enum MixPlanner {
    /// How far a song may be stretched before it sounds wrong (6%).
    public static let maxStretch = 0.06
    /// The wide stretch limit for material that tolerates it (16%): pass it as `maxStretch`.
    public static let wideStretch = 0.16

    /// The octave of `bpm` closest to `target` (a 70 BPM song against 140 becomes 140).
    public static func octaveAdjusted(_ bpm: Double, nearest target: Double) -> Double {
        guard bpm > 0, target > 0 else { return bpm }
        var candidate = bpm
        while candidate * 2 <= target { candidate *= 2 }
        while candidate / 2 >= target { candidate /= 2 }
        let options = [candidate / 2, candidate, candidate * 2]
        return options.min { abs(log($0 / target)) < abs(log($1 / target)) } ?? candidate
    }

    /// The rate to play `incoming` at so its beat matches `outgoing`, clamped to `maxStretch`.
    /// The incoming song's tempo after the rate is `incoming * ratio`, which must equal the outgoing one.
    public static func tempoRatio(outgoing: Double, incoming: Double, maxStretch: Double = maxStretch) -> Double {
        guard outgoing > 0, incoming > 0 else { return 1 }
        let ratio = outgoing / octaveAdjusted(incoming, nearest: outgoing)
        return min(max(ratio, 1 - maxStretch), 1 + maxStretch)
    }

    /// Plans the real end-of-song mix: the fade starts on the last phrase boundary of the outgoing song before
    /// the fade would normally begin (so it lands on a musical boundary), and the incoming song starts on its own
    /// first downbeat so the two grids are in phase when the fade begins.
    public static func planFinalPhrase(outgoing: BeatGrid, incoming: BeatGrid, at time: TimeInterval,
                                       duration: TimeInterval, crossfade: TimeInterval,
                                       maxStretch: Double = maxStretch,
                                       pitchMode: PitchMode = .turntable) -> MixPlan {
        let ratio = tempoRatio(outgoing: outgoing.bpm, incoming: incoming.bpm, maxStretch: maxStretch)
        let desired = min(max(0.5, crossfade), duration / 2)
        let phrase = max(0.1, outgoing.secondsPerPhrase)
        let target = duration - desired
        let origin = outgoing.barTime(outgoing.phraseStartBar)
        let index = Int(((target - origin) / phrase).rounded(.down))
        var start = max(0, origin + Double(index) * phrase)
        // We've passed that boundary: use the next one, or start now if the song is about to end.
        if start < time - 0.12 {
            start = outgoing.nextPhrase(after: time)
            if start > duration { start = time }
        }
        let length = min(crossfade, max(0.5, duration - start))
        return MixPlan(tempoRatio: ratio,
                       crossfadeStart: max(time, start),
                       incomingStart: incoming.phraseBoundary(atOrAfter: 0),
                       crossfadeDuration: length,
                       phraseBeats: outgoing.beatsPerBar * outgoing.barsPerPhrase,
                       bassSwapProgress: 0.5,
                       pitchMode: pitchMode)
    }

    /// Plans a phrase-aligned crossfade: it starts on a phrase boundary of the outgoing song, the incoming
    /// song starts on one of its own, and the incoming song is pitched to the outgoing tempo.
    public static func plan(outgoing: BeatGrid, incoming: BeatGrid, at time: TimeInterval,
                            crossfade: TimeInterval, maxStretch: Double = maxStretch,
                            pitchMode: PitchMode = .turntable) -> MixPlan {
        let ratio = tempoRatio(outgoing: outgoing.bpm, incoming: incoming.bpm, maxStretch: maxStretch)
        let length = max(0.5, min(crossfade, outgoing.secondsPerPhrase))
        return MixPlan(tempoRatio: ratio,
                       crossfadeStart: outgoing.nextPhrase(after: time),
                       incomingStart: incoming.phraseBoundary(atOrAfter: 0),
                       crossfadeDuration: length,
                       phraseBeats: outgoing.beatsPerBar * outgoing.barsPerPhrase,
                       bassSwapProgress: 0.5,
                       pitchMode: pitchMode)
    }

    /// Slack (in seconds) for "not after" comparisons, so rounding noise never rejects a phrase that does fit.
    private static let tolerance = 1e-6

    /// How many bars one mix phrase should span: `preferred` (8, 16 or 32) snapped up to a whole number of the
    /// song's own phrases, so the mix starts on one of its real phrase boundaries (16 bars on an 8-bar song,
    /// 18 on a 6-bar one). A song whose own phrase is already longer than `preferred` keeps its own phrase.
    public static func phraseBars(for grid: BeatGrid, preferred: Int) -> Int {
        let phrase = max(1, grid.barsPerPhrase)
        let wanted = max(1, preferred)
        guard wanted > phrase else { return phrase }
        return Int((Double(wanted) / Double(phrase)).rounded(.up)) * phrase
    }

    /// Plans a mix that spans exactly `phraseBars` bars of the outgoing song: the crossfade is the whole last
    /// phrase that starts at or after `time` and still ends by `duration`, and the incoming song starts on its
    /// own first downbeat so the two first bars land together. `nil` when no complete phrase fits.
    public static func planPhrase(outgoing: BeatGrid, incoming: BeatGrid, at time: TimeInterval,
                                  duration: TimeInterval, phraseBars: Int,
                                  maxStretch: Double = maxStretch,
                                  pitchMode: PitchMode = .turntable) -> MixPlan? {
        let bars = max(1, phraseBars)
        let bar = outgoing.secondsPerBar
        guard bar.isFinite, bar > 0, time.isFinite, duration.isFinite else { return nil }
        let length = Double(bars) * bar
        // The last boundary a complete phrase may end on, then back up one whole phrase onto the phrase grid.
        var start = outgoing.barIndex(at: duration) - bars
        start -= (((start - outgoing.phraseStartBar) % bars) + bars) % bars
        guard start >= max(0, outgoing.barIndex(atOrAfter: time)) else { return nil }
        let crossfadeStart = outgoing.barTime(start)
        guard crossfadeStart >= 0, crossfadeStart + length <= duration + tolerance else { return nil }
        return MixPlan(tempoRatio: tempoRatio(outgoing: outgoing.bpm, incoming: incoming.bpm, maxStretch: maxStretch),
                       crossfadeStart: crossfadeStart,
                       incomingStart: incoming.phraseBoundary(atOrAfter: 0),
                       crossfadeDuration: length,
                       phraseBeats: bars * outgoing.beatsPerBar,
                       bassSwapProgress: 0.5,
                       pitchMode: pitchMode)
    }

/// The incoming playback rate that keeps the two songs in phase across a whole overlap, not just at its
    /// start. Tempo matching only the opening leaves the end out of phase when either song's tempo drifts (an old
    /// record, a rip at a slightly wrong speed); a DJ rides the pitch to fix it. Solving for the average period
    /// over the overlap puts the first and the last beat together.
    ///
    /// Periods are seconds per beat and residuals the measured offsets of the first and last beat, both in the
    /// source's own time. Returns nil when the correction would be larger than `maxStretch` (nothing musical left).
    public static func driftCorrectedRate(outgoingPeriod: Double, outgoingLastResidual: Double,
                                          incomingPeriod: Double, incomingLastResidual: Double,
                                          outgoingRate: Double, beatCount: Int,
                                          maxStretch: Double = 0.03) -> Double? {
        guard outgoingPeriod > 0, incomingPeriod > 0, outgoingRate > 0, beatCount >= 2 else { return nil }
        let beats = Double(beatCount - 1)
        let outgoingSpan = outgoingPeriod * beats + outgoingLastResidual
        let incomingSpan = incomingPeriod * beats + incomingLastResidual
        guard outgoingSpan > 0, incomingSpan > 0 else { return nil }
        let rate = outgoingRate * incomingSpan / outgoingSpan
        guard rate.isFinite, rate > 0, abs(rate / outgoingRate - 1) <= maxStretch else { return nil }
        return rate
    }

    /// The next boundary of `outgoing` at or after `time` a mix could start on: a phrase boundary when it is
    /// within `maxWait` seconds, otherwise the next bar boundary; `nil` when even a bar is further than `maxWait`.
    /// `bars` is how many whole bars lie between `time` and `start` (0 when it is less than a bar away).
    public static func nextPhraseStart(outgoing: BeatGrid, at time: TimeInterval,
                                       maxWait: TimeInterval) -> (start: TimeInterval, bars: Int)? {
        guard outgoing.secondsPerBar.isFinite, outgoing.secondsPerBar > 0,
              time.isFinite, maxWait.isFinite else { return nil }
        let phraseBar = outgoing.phraseBarIndex(atOrAfter: time)
        let phraseStart = outgoing.barTime(phraseBar)
        if phraseStart - time <= maxWait + tolerance {
            return (phraseStart, outgoing.bars(from: time, to: phraseBar))
        }
        let bar = outgoing.barIndex(atOrAfter: time)
        let barStart = outgoing.barTime(bar)
        guard barStart - time <= maxWait + tolerance else { return nil }
        return (barStart, outgoing.bars(from: time, to: bar))
    }
}