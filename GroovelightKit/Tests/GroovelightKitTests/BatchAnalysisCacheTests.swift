import Foundation
import GRDB
import Testing
@testable import LibraryKit

struct BatchAnalysisCacheTests {
    @Test func adjacentCueTracksReuseBytesOnlyForTheSameRevision() throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([1, 2]).write(to: file)
        func region(_ index: Int64) throws -> BatchAnalysisCache.Fingerprint {
            try BatchAnalysisCache.Song(id: index, path: file.path, startTime: Double(index),
                                        endTime: Double(index + 1), fileSize: 2, duration: 1).fingerprint()
        }
        var reads = 0
        func load() throws -> Data {
            reads += 1
            return try Data(contentsOf: file)
        }
        var buffer = BatchAnalysisCache.CueBuffer()
        let first = try region(0)
        let second = try region(1)
        #expect(first != second)
        let a = try buffer.read(first, keep: true, load: load)
        let b = try buffer.read(second, keep: true, load: load)
        #expect(a == b)
        #expect(reads == 1)

        // A same-size replacement at the same path must not inherit the old file's bytes.
        try Data([3, 4]).write(to: file, options: .atomic)
        let third = try region(2)
        let c = try buffer.read(third, keep: false, load: load)
        #expect(c == Data([3, 4]))
        #expect(reads == 2)
        _ = try buffer.read(third, keep: false, load: load)
        #expect(reads == 3)
    }

    @Test func planAndResumePreserveLegacyLibraryAndSeparateCueRegions() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = directory.appending(path: "Library.sqlite")
        let audio = directory.appending(path: "album.wav")
        try Data([1, 2]).write(to: audio)
        let db = try DatabaseQueue(path: library.path)
        try db.write {
            try $0.execute(sql: """
                CREATE TABLE track(id INTEGER PRIMARY KEY, path TEXT, audioPath TEXT, fileSize INTEGER,
                                   duration REAL, startTime REAL, endTime REAL);
                INSERT INTO track VALUES (1,'cue#1',?,2,20,0,20),(2,'cue#2',?,2,20,20,40);
                """, arguments: [audio.path, audio.path])
        }
        let original = try Data(contentsOf: library)
        let songs = try BatchAnalysisCache.tracks(libraryURL: library)
        #expect(songs.map(\.id) == [1, 2])
        #expect(try BatchAnalysisCache.analysis(libraryURL: library, url: audio, start: 0, end: 20) == nil)
        #expect(!FileManager.default.fileExists(atPath: BatchAnalysisCache.location(for: library).path))
        let store = try BatchAnalysisCache(libraryURL: library)
        let key = try songs[0].fingerprint()
        let result = AudioAnalysis(grid: nil, key: nil, firstKick: 0.075)
        try store.save(key, analysis: result, overview: Data([0]))
        let second = try songs[1].fingerprint()
        let other = AudioAnalysis(grid: nil, key: nil, firstKick: 0.25)
        try store.save(second, analysis: other, overview: Data([1]))
        #expect(try BatchAnalysisCache.analysis(libraryURL: library, url: audio, start: 20, end: 40) == other)
        #expect(try !store.contains(key)) // A corrupt overview needs repair on the next pass.
        #expect(try !store.contains(songs[1].fingerprint()))
        #expect(try BatchAnalysisCache.analysis(libraryURL: library, url: audio, start: 0, end: 20) == result)
        #expect(try BatchAnalysisCache.overview(libraryURL: library, url: audio, start: 0, end: 20) == nil)
        try Data([1, 2, 3]).write(to: audio)
        #expect(try BatchAnalysisCache.analysis(libraryURL: library, url: audio, start: 0, end: 20) == nil)
        #expect(try !store.contains(songs[0].fingerprint()))
        #expect(try Data(contentsOf: library) == original)
        try db.write {
            try $0.execute(sql: "ALTER TABLE track ADD COLUMN gridLocked INTEGER; UPDATE track SET gridLocked = 1 WHERE id = 1")
        }
        #expect(try BatchAnalysisCache.tracks(libraryURL: library).map(\.id) == [2])
    }
}
