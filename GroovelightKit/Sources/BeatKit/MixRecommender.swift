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
        // A track with no detected key is still mixable, but ranks below one we know fits.
        let keyPenalty: Double
        if let currentKey {
            keyPenalty = candidateKey.map { Double(currentKey.distance(to: $0)) } ?? 1.5
        } else {
            keyPenalty = 0
        }
        return error / limit + keyPenalty * 0.18
    }
}
