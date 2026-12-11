import Foundation

/// A song's tempo and where its beats fall: what a beat-matched mix needs to line two songs up.
public struct BeatGrid: Sendable, Equatable, Codable {
    /// Beats per minute (the perceptual tempo, not a half or double of it where the estimator could tell).
    public var bpm: Double
    /// Time in seconds of one beat, the anchor every other beat is counted from.
    public var firstBeat: TimeInterval
    /// How sure the estimator was, 0...1. Low confidence means the grid may be off.
    public var confidence: Double
    /// Beats in a bar (4 for 4/4, which almost all dance music is).
    public var beatsPerBar: Int
    /// Bars in a phrase: the unit DJs mix on (8 bars is the classic).
    public var barsPerPhrase: Int

    public init(bpm: Double, firstBeat: TimeInterval, confidence: Double = 1,
                beatsPerBar: Int = 4, barsPerPhrase: Int = 8) {
        self.bpm = bpm
        self.firstBeat = firstBeat
        self.confidence = confidence
        self.beatsPerBar = max(1, beatsPerBar)
        self.barsPerPhrase = max(1, barsPerPhrase)
    }

    public var secondsPerBeat: Double { bpm > 0 ? 60 / bpm : .infinity }
    public var secondsPerBar: Double { secondsPerBeat * Double(beatsPerBar) }
    public var secondsPerPhrase: Double { secondsPerBar * Double(barsPerPhrase) }

    /// The index (may be negative) of the last beat at or before `time`.
    public func beatIndex(at time: TimeInterval) -> Int {
        guard secondsPerBeat.isFinite else { return 0 }
        return Int(((time - firstBeat) / secondsPerBeat).rounded(.down))
    }

    /// Time of beat `index` (0 is `firstBeat`).
    public func beatTime(_ index: Int) -> TimeInterval {
        firstBeat + Double(index) * secondsPerBeat
    }

    /// Time of the first beat strictly after `time`.
    public func nextBeat(after time: TimeInterval) -> TimeInterval {
        beatTime(beatIndex(at: time) + 1)
    }

    /// Time of the first phrase boundary (every `barsPerPhrase` bars) strictly after `time`.
    public func nextPhrase(after time: TimeInterval) -> TimeInterval {
        guard secondsPerPhrase.isFinite, secondsPerPhrase > 0 else { return time }
        let index = ((time - firstBeat) / secondsPerPhrase).rounded(.down)
        return firstBeat + (index + 1) * secondsPerPhrase
    }

    /// How far `time` is from the nearest beat, in seconds (negative: before it).
    public func offset(at time: TimeInterval) -> TimeInterval {
        guard secondsPerBeat.isFinite else { return 0 }
        let beats = (time - firstBeat) / secondsPerBeat
        return (beats - beats.rounded()) * secondsPerBeat
    }

    /// True when `time` is within `tolerance` seconds of a beat.
    public func isOnBeat(_ time: TimeInterval, tolerance: TimeInterval = 0.02) -> Bool {
        abs(offset(at: time)) <= tolerance
    }

    // MARK: - Bars and boundaries at or after a time

    /// Slack (in bars) when snapping a time to a boundary, so rounding noise never skips one.
    private static let boundarySlack = 1e-9

    /// The index of the last bar boundary at or before `time` (0 is `firstBeat`).
    public func barIndex(at time: TimeInterval) -> Int {
        guard secondsPerBar.isFinite, secondsPerBar > 0 else { return 0 }
        return Int(((time - firstBeat) / secondsPerBar + Self.boundarySlack).rounded(.down))
    }

    /// The index of the first bar boundary at or after `time` (0 is `firstBeat`).
    public func barIndex(atOrAfter time: TimeInterval) -> Int {
        guard secondsPerBar.isFinite, secondsPerBar > 0 else { return 0 }
        return Int(((time - firstBeat) / secondsPerBar - Self.boundarySlack).rounded(.up))
    }

    /// Time of bar boundary `index` (0 is `firstBeat`).
    public func barTime(_ index: Int) -> TimeInterval {
        firstBeat + Double(index) * secondsPerBar
    }

    /// The bar index of the first phrase boundary at or after `time` (a whole number of `barsPerPhrase` bars).
    public func phraseBarIndex(atOrAfter time: TimeInterval) -> Int {
        let first = barIndex(atOrAfter: time)
        let phrase = max(1, barsPerPhrase)
        let offset = ((first % phrase) + phrase) % phrase
        return offset == 0 ? first : first + (phrase - offset)
    }

    /// Time of the first bar boundary at or after `time`.
    public func barBoundary(atOrAfter time: TimeInterval) -> TimeInterval {
        barTime(barIndex(atOrAfter: time))
    }

    /// Time of the first phrase boundary at or after `time` (`nextPhrase(after:)` is strictly after).
    public func phraseBoundary(atOrAfter time: TimeInterval) -> TimeInterval {
        barTime(phraseBarIndex(atOrAfter: time))
    }

    /// Time of the first bar boundary strictly after `time`.
    public func nextBar(after time: TimeInterval) -> TimeInterval {
        barTime(barIndex(at: time) + 1)
    }

    /// How many whole bars lie between `time` and the bar boundary `index` (0 when it is less than a bar away).
    public func bars(from time: TimeInterval, to index: Int) -> Int {
        max(0, index - barIndex(atOrAfter: time))
    }
}