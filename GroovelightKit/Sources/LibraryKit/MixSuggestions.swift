import BeatKit
import Foundation
import GRDB

public extension LibraryDatabase {
    /// Songs that can follow a track in a beat-matched mix: tempo within the stretch limit (octave included)
    /// and, where a key is known, the closest on the Camelot wheel. Best candidates first.
    static func mixSuggestions(_ db: Database, for track: Track, limit: Int = 30) throws -> [Track] {
        guard let id = track.id, let bpm = track.bpm, bpm > 0 else { return [] }
        let target = Double(bpm)
        var conditions: [String] = []
        var arguments: [DatabaseValueConvertible] = [id]
        // A 70 BPM song can mix with 70, 140 or 35 BPM; allow a little more than the stretch limit so the
        // ranker can do the exact test after fetching.
        for tempo in [target / 2, target, target * 2] where tempo >= 50 && tempo <= 220 {
            conditions.append("bpm BETWEEN ? AND ?")
            arguments.append(tempo / 1.09)
            arguments.append(tempo * 1.09)
        }
        guard !conditions.isEmpty else { return [] }
        let candidates = try Track.fetchAll(db, sql: """
            SELECT * FROM track WHERE id != ? AND bpm IS NOT NULL
            AND (\(conditions.joined(separator: " OR "))) LIMIT 1500
            """, arguments: StatementArguments(arguments))
        let currentKey = track.keyTonic.map { MusicalKey(tonic: $0, isMinor: track.keyMinor ?? false) }
        let scored = candidates.compactMap { candidate -> (Track, Double)? in
            guard let bpm = candidate.bpm else { return nil }
            let key = candidate.keyTonic.map { MusicalKey(tonic: $0, isMinor: candidate.keyMinor ?? false) }
            guard let score = MixRecommender.score(currentBPM: target, currentKey: currentKey,
                                                    candidateBPM: Double(bpm), candidateKey: key) else { return nil }
            return (candidate, score)
        }
        return scored.sorted { $0.1 < $1.1 }.prefix(limit).map(\.0)
    }
}
