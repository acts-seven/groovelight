import BeatKit
import Foundation
import GRDB
import LibraryKit
import Testing

struct GridCorrectionHistoryTests {
    @Test func manualEditsKeepSourceAndBothValuesAndCanBeRetried() throws {
        let library = try LibraryDatabaseTests.seeded()
        let id = try #require(try library.trackLocations().first?.id)
        try library.writer.write { db in
            try db.execute(sql: """
                UPDATE track SET bpm = 120, bpmExact = 120.02, beatPhase = 0.19, beatsPerBar = 4,
                barsPerPhrase = 8, tempoAnalysisVersion = 2 WHERE id = ?
                """, arguments: [id])
        }
        let fixed = BeatGrid(bpm: 120.125, firstBeat: 0.07)
        try library.setGrid(fixed, trackId: id)
        try library.setGrid(fixed, trackId: id)
        try library.writer.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM gridCorrection WHERE trackId = ?", arguments: [id])
            let r = try #require(rows.first)
            #expect(rows.count == 1)
            #expect(r["priorBPM"] as Double == 120.02)
            #expect(r["correctedBPM"] as Double == fixed.bpm)
            #expect(r["priorPhase"] as Double == 0.19)
            #expect(r["correctedPhase"] as Double == fixed.firstBeat)
            #expect(r["priorAnalysisVersion"] as Int == 2)
            #expect(r["priorLocked"] as Bool == false)
            #expect(r["sourcePath"] as String == (try LibraryDatabase.track(db, id: id))?.path)
        }
        try library.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_grid BEFORE UPDATE OF beatPhase ON track
                BEGIN SELECT RAISE(ABORT, 'fixture'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try library.setGrid(BeatGrid(bpm: 121, firstBeat: 0.1), trackId: id) }
        #expect(try library.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM gridCorrection") } == 1)
    }
}
