import Foundation

/// Ranks songs for Mix this next: tempo has to be mixable (octave aside), then compatible keys win.
public enum MixRecommender {
    /// Lower is better. Nil means the tempo cannot be matched within the stretch limit.
    public static func score(currentBPM: Double, currentKey: MusicalKey?,
                             candidateBPM: Double, candidateKey: MusicalKey?,
                             maxStretch: Double = MixPlanner.maxStretch) -> Double? {
        guard currentBPM > 0, candidateBPM > 0 else { return nil }
        let adjusted = MixPlanner.octaveAdjusted(candidateBPM, nearest: currentBPM)
        let error = abs(log(adjusted / currentBPM))
        let limit = log(1 + maxStretch)
        guard error <= limit else { return nil }
        // A track with no detected key is still mixable: it only costs a little, because an unknown key
        // may well fit. A known key that clashes is the worst case, and must rank below the unknown one.
        let keyPenalty: Double
        if let currentKey {
            keyPenalty = candidateKey.map { Double(currentKey.distance(to: $0)) } ?? 0.3
        } else {
            keyPenalty = 0
        }
        return error / limit + keyPenalty * 0.18
    }
}
