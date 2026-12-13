import BeatKit
import Foundation
import GRDB

/// A song the auto-DJ may play next. The struct lives in BeatKit beside `AutoMixPicker` (which cannot see LibraryKit);
/// LibraryKit re-exports it under this name, so `import LibraryKit` is enough to use it.
public typealias AutoMixCandidate = BeatKit.AutoMixCandidate

public extension LibraryDatabase {
    /// Songs worth scoring for the auto-DJ's next pick: with a tempo, not among `ids` (the queue and the song playing),
    /// and within a generous band of `currentBPM` an octave either way, so a 70 BPM song is a candidate for a 140 BPM
    /// one. The band is wider than the stretch limit on purpose: `AutoMixPicker` makes the exact call, this only keeps
    /// the library out of memory. Most recently added first, at most `limit` rows.
    func autoMixCandidates(currentBPM: Double, excluding ids: [Int64], limit: Int) throws -> [AutoMixCandidate] {
        try writer.read { try Self.autoMixCandidates($0, currentBPM: currentBPM, excluding: ids, limit: limit) }
    }

    static func autoMixCandidates(_ db: Database, currentBPM: Double, excluding ids: [Int64], limit: Int) throws -> [AutoMixCandidate] {
        guard currentBPM > 0, limit > 0 else { return [] }
        // The exact tempo where there is one, the rounded one otherwise.
        let bpmColumn = "COALESCE(bpmExact, bpm)"
        var conditions = ["\(bpmColumn) IS NOT NULL", "\(bpmColumn) > 0"]
        var values: [(any DatabaseValueConvertible)?] = []
        if ids.count > 512 {
            // A whole-library queue exceeds SQLite's host-parameter limit on many builds.
            conditions.append("id NOT IN (SELECT value FROM json_each(?))")
            values.append(String(decoding: try JSONEncoder().encode(ids), as: UTF8.self))
        } else if !ids.isEmpty {
            conditions.append("id NOT IN (\(Array(repeating: "?", count: ids.count).joined(separator: ", ")))")
            for id in ids { values.append(id) }
        }
        var bands: [String] = []
        for center in [currentBPM / 2, currentBPM, currentBPM * 2] where center >= 30 && center <= 300 {
            bands.append("\(bpmColumn) BETWEEN ? AND ?")
            values.append(center / 1.12)
            values.append(center * 1.12)
        }
        guard !bands.isEmpty else { return [] }
        conditions.append("(\(bands.joined(separator: " OR ")))")
        values.append(limit)
        let statementArguments = StatementArguments(values)
        return try Row.fetchAll(db, sql: """
            SELECT id, COALESCE(bpmExact, bpm) AS bpmValue, keyTonic, keyMinor, genre, year, loudness,
                   COALESCE(NULLIF(TRIM(artist), ''), NULLIF(TRIM(albumArtist), ''), 'Unknown Artist') AS artist,
                   playCount, lastPlayedAt
            FROM track
            WHERE \(conditions.joined(separator: " AND "))
            ORDER BY dateAdded DESC, id DESC
            LIMIT ?
            """, arguments: statementArguments).map { row in
            let tonic: Int? = row["keyTonic"]
            let minor: Bool? = row["keyMinor"]
            let bpm: Double = row["bpmValue"]
            return AutoMixCandidate(id: row["id"], bpm: bpm,
                                    key: tonic.map { MusicalKey(tonic: $0, isMinor: minor ?? false) },
                                    genre: row["genre"], year: row["year"], loudness: row["loudness"],
                                    artist: row["artist"], playCount: row["playCount"],
                                    lastPlayedAt: row["lastPlayedAt"])
        }
    }
}
