import Foundation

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
}

/// Plans beat-matched mixes: octave-correct tempo matching, phrase-aligned starts, and stretch limits.
public enum MixPlanner {
    /// How far a song may be stretched before it sounds wrong (8%).
    public static let maxStretch = 0.08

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
                                       maxStretch: Double = maxStretch) -> MixPlan {
        let ratio = tempoRatio(outgoing: outgoing.bpm, incoming: incoming.bpm, maxStretch: maxStretch)
        let desired = min(max(0.5, crossfade), duration / 2)
        let phrase = max(0.1, outgoing.secondsPerPhrase)
        let target = duration - desired
        let index = Int(((target - outgoing.firstBeat) / phrase).rounded(.down))
        var start = max(0, outgoing.firstBeat + Double(index) * phrase)
        // We've passed that boundary: use the next one, or start now if the song is about to end.
        if start < time - 0.12 {
            start = outgoing.nextPhrase(after: time)
            if start > duration { start = time }
        }
        let length = min(crossfade, max(0.5, duration - start))
        return MixPlan(tempoRatio: ratio,
                       crossfadeStart: max(time, start),
                       incomingStart: incoming.nextPhrase(after: 0),
                       crossfadeDuration: length,
                       phraseBeats: outgoing.beatsPerBar * outgoing.barsPerPhrase,
                       bassSwapProgress: 0.5)
    }

    /// Plans a phrase-aligned crossfade: it starts on a phrase boundary of the outgoing song, the incoming
    /// song starts on one of its own, and the incoming song is pitched to the outgoing tempo.
    public static func plan(outgoing: BeatGrid, incoming: BeatGrid, at time: TimeInterval,
                            crossfade: TimeInterval, maxStretch: Double = maxStretch) -> MixPlan {
        let ratio = tempoRatio(outgoing: outgoing.bpm, incoming: incoming.bpm, maxStretch: maxStretch)
        let length = max(0.5, min(crossfade, outgoing.secondsPerPhrase))
        return MixPlan(tempoRatio: ratio,
                       crossfadeStart: outgoing.nextPhrase(after: time),
                       incomingStart: incoming.nextPhrase(after: 0),
                       crossfadeDuration: length,
                       phraseBeats: outgoing.beatsPerBar * outgoing.barsPerPhrase,
                       bassSwapProgress: 0.5)
    }
}