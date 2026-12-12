import Foundation

/// A musical key: the pitch class of the tonic and whether the song is major or minor.
/// Pitch classes follow MIDI notation (0 = C, 1 = C♯, ... 11 = B).
public struct MusicalKey: Sendable, Hashable, Codable {
    public var tonic: Int
    public var isMinor: Bool

    public init(tonic: Int, isMinor: Bool) {
        self.tonic = ((tonic % 12) + 12) % 12
        self.isMinor = isMinor
    }

    private static let names = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]

    /// Human-readable key, e.g. "Am" or "F♯".
    public var display: String { Self.names[tonic] + (isMinor ? "m" : "") }

    /// Camelot wheel code: a number and A (minor) or B (major). Relative major/minor keys share the number.
    public var camelot: String {
        let majors = [8, 3, 10, 5, 12, 7, 2, 9, 4, 11, 6, 1]
        let index = isMinor ? (tonic + 3) % 12 : tonic
        return "\(majors[index])\(isMinor ? "A" : "B")"
    }

    /// How well two keys mix, as steps round the Camelot wheel. The wheel is a circle of fifths, so one step
    /// is a perfect fifth, two a whole tone, three a minor third, four a major third, five (or seven) a minor
    /// second and six the tritone. The further round, the worse, and the tritone is the worst of all.
    /// 0 = identical or relative (same Camelot number), 1 = a perfect fifth, 2 = a whole tone or a minor
    /// third, 3 = the dissonant side of the wheel (a major third or worse). Lower is better.
    public func distance(to other: MusicalKey) -> Int {
        if camelot.dropLast() == other.camelot.dropLast() { return 0 }
        let a = Int(camelot.dropLast()) ?? 0
        let b = Int(other.camelot.dropLast()) ?? 0
        let difference = abs(a - b)
        // The wheel is a circle: 11 steps one way is 1 step the other.
        let steps = min(difference, 12 - difference)
        switch steps {
        case 1: return 1
        case 2, 3: return 2
        default: return 3
        }
    }
}

/// A detected key and how sure the detector was (0...1).
public struct KeyEstimate: Sendable, Hashable, Codable {
    public var key: MusicalKey
    public var confidence: Double

    public init(key: MusicalKey, confidence: Double) {
        self.key = key
        self.confidence = confidence
    }
}
