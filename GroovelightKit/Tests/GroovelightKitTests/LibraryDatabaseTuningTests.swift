import Foundation
import GRDB
import Testing
@testable import LibraryKit

/// The library file's settings and indexes, the narrow listing queries, the incremental composer grouping and
/// duplicate detection.
struct LibraryDatabaseTuningTests {
    // MARK: - Settings and schema

    @Test func fileDatabaseRunsInWALWithNormalSynchronous() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("groovelight-wal-\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix)) }
        }
        let database = try LibraryDatabase(url: url)
        let (journal, synchronous) = try database.writer.read { db in
            (try String.fetchOne(db, sql: "PRAGMA journal_mode"), try Int.fetchOne(db, sql: "PRAGMA synchronous"))
        }
        #expect(journal?.lowercased() == "wal")
        #expect(synchronous == 1) // NORMAL

        // In memory SQLite has no WAL file, but the synchronous setting is explicit there too.
        let memory = try LibraryDatabase.inMemory()
        #expect(try memory.writer.read { try Int.fetchOne($0, sql: "PRAGMA synchronous") } == 1)
    }

    @Test func queryIndexesAreMigrated() throws {
        let database = try LibraryDatabase.inMemory()
        let (indexes, migrations) = try database.writer.read { db in
            (try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"),
             try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"))
        }
        for name in ["track_on_title_nocase", "track_on_isLoved", "track_on_albumKey_discNumber_trackNumber",
                     "track_on_musicBrainzRecordingId", "playlistItem_on_playlistId_position"] {
            #expect(indexes.contains(name), "\(name) missing")
        }
        #expect(migrations.contains("v24-queryIndexes"))
        #expect(migrations.contains("v25-appleMusicPersistentID"))
    }

    // MARK: - Narrow listing queries

    @Test func listingsMatchTheFullRows() throws {
        let database = try LibraryDatabaseTests.seeded()
        let key = Track.makeAlbumKey(album: "Abbey Road", albumArtist: nil, artist: "The Beatles", isCompilation: false)
        let (listing, full) = try database.writer.read { db in
            (try LibraryDatabase.albumTracksListing(db, albumKey: key), try LibraryDatabase.tracks(db, albumKey: key))
        }
        #expect(listing.map(\.id) == full.compactMap(\.id))
        #expect(listing.map(\.title) == full.map(\.title))
        #expect(listing.map(\.duration) == full.map(\.duration))
        #expect(listing.map(\.albumKey) == full.map(\.albumKey))

        let (all, allFull) = try database.writer.read { db in
            (try LibraryDatabase.allTracksListing(db), try LibraryDatabase.allTracks(db))
        }
        #expect(all.map(\.id) == allFull.compactMap(\.id))
        #expect(all.map(\.title) == allFull.map(\.title))
        #expect(all.map(\.artist) == allFull.map(\.artist))
    }

    // MARK: - Incremental composer grouping

    @Test func composerGroupingOnlyRecomputesTheTouchedAlbums() throws {
        let database = try LibraryDatabase.inMemory()
        let root = try database.addRoot(path: "/music", bookmark: Data())
        func song(_ title: String, artist: String, album: String, number: Int, genre: String, composer: String?) throws -> Track {
            var track = LibraryDatabaseTests.makeTrack(rootId: root.id!, title, artist: artist, album: album, number: number)
            track.genre = genre
            track.composer = composer
            let pending = track
            return try database.writer.write { db in
                var inserted = pending
                try inserted.insert(db)
                return inserted
            }
        }
        let seasons = try song("Spring", artist: "Rachel Podger", album: "The Four Seasons", number: 1, genre: "Classical", composer: "Antonio Vivaldi")
        _ = try song("Gloria", artist: "Jordi Savall", album: "Gloria", number: 1, genre: "Baroque", composer: "Vivaldi")
        let beatles = try song("Come Together", artist: "The Beatles", album: "Abbey Road", number: 1, genre: "Rock", composer: "Lennon-McCartney")
        let synthesis = try song("Lacrymosa", artist: "Evanescence", album: "Synthesis", number: 1, genre: "Classical", composer: "Amy Lee")
        let fallen = try song("Going Under", artist: "Evanescence", album: "Fallen", number: 1, genre: "Rock", composer: "Amy Lee")

        try database.writer.write { db in try LibraryDatabase.refreshComposerGroups(db) }
        func group(_ id: Int64?) throws -> String? {
            try database.writer.read { db in try String.fetchOne(db, sql: "SELECT composerGroup FROM track WHERE id = ?", arguments: [id]) }
        }
        #expect(try group(seasons.id) == "Antonio Vivaldi")
        #expect(try group(beatles.id) == nil)
        #expect(try group(synthesis.id) == nil) // Evanescence has a rock album

        // A wrong value on an unrelated album is not touched: only the changed album is read.
        try database.writer.write { db in try db.execute(sql: "UPDATE track SET composerGroup = 'WRONG' WHERE id = ?", arguments: [beatles.id]) }
        try database.writer.write { db in try LibraryDatabase.refreshComposerGroups(db, albumKeys: [seasons.albumKey]) }
        #expect(try group(beatles.id) == "WRONG")
        #expect(try group(seasons.id) == "Antonio Vivaldi")

        // Making the other Evanescence album classical brings the first one back too (they share an artist).
        try database.writer.write { db in try db.execute(sql: "UPDATE track SET genre = 'Classical' WHERE id = ?", arguments: [fallen.id]) }
        try database.writer.write { db in try LibraryDatabase.refreshComposerGroups(db, albumKeys: [fallen.albumKey]) }
        #expect(try group(synthesis.id) == "Amy Lee")
        #expect(try group(fallen.id) == "Amy Lee")
    }

    // MARK: - Duplicate detection

    @Test func duplicateGroupsFindLikelyCopies() throws {
        let database = try LibraryDatabaseTests.seeded()
        #expect(try database.writer.read { try LibraryDatabase.duplicateGroups($0) }.isEmpty)

        let (comeTogether, copies) = try database.writer.write { db -> (Track, [Int64]) in
            let original = try #require(try Track.fetchOne(db, sql: "SELECT * FROM track WHERE title = 'Come Together'"))
            // A second rip: same song, other file, half a second longer.
            var copy = original
            copy.id = nil
            copy.path = "/music/The Beatles/Abbey Road/01 Come Together (copy).flac"
            copy.duration += 0.4
            try copy.insert(db)
            // Two files with the same MusicBrainz recording but different titles and lengths.
            var first = original
            first.id = nil
            first.path = "/music/mbid-a.flac"
            first.title = "Paranoid Android"
            first.musicBrainzRecordingId = "recording-1"
            first.duration = 100
            try first.insert(db)
            var second = first
            second.id = nil
            second.path = "/music/mbid-b.flac"
            second.title = "Paranoid Android (Remaster)"
            second.duration = 111
            try second.insert(db)
            return (original, [copy.id ?? 0, first.id ?? 0, second.id ?? 0])
        }

        let groups = try database.writer.read { try LibraryDatabase.duplicateGroups($0) }
        let byRecording = try #require(groups.first { $0.reason == .musicBrainzRecordingId })
        #expect(Set(byRecording.trackIds) == [copies[1], copies[2]])
        let byTags = try #require(groups.first { $0.reason == .titleArtistDuration })
        #expect(Set(byTags.trackIds) == [comeTogether.id!, copies[0]])
        // Each copy is in one group only.
        #expect(groups.count == 2)
    }
}
