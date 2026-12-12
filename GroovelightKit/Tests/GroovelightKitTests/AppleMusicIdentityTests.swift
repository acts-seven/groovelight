import Foundation
import Testing
@testable import LibraryKit

/// Apple Music's persistent ids and lengths: parsed from the XML, kept in the library, and used by the matcher.
struct AppleMusicIdentityTests {
    static let sample = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple Computer//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Tracks</key>
        <dict>
            <key>1</key>
            <dict>
                <key>Name</key><string>Loved Song</string>
                <key>Size</key><integer>1234</integer>
                <key>Total Time</key><integer>215000</integer>
                <key>Persistent ID</key><string>0123456789ABCDEF</string>
                <key>Location</key><string>file:///Volumes/Old/Song.aif</string>
            </dict>
        </dict>
    </dict>
    </plist>
    """

    @Test func parsesPersistentIDAndDuration() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("library-\(UUID().uuidString).xml")
        try Self.sample.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let track = try #require(try AppleMusicXML.tracks(from: url).first)
        #expect(track.persistentID == "0123456789ABCDEF")
        #expect(track.duration == 215)
    }

    @Test func matchesInOrderPathPersistentIDNameSizeDurationName() {
        let matcher = TrackMatcher(tracks: [
            TrackLocation(id: 1, path: "/music/A/Song.aif", fileSize: 10, duration: 100),
            TrackLocation(id: 2, path: "/music/B/Song.aif", fileSize: 20, duration: 200, persistentID: "PID-2"),
            TrackLocation(id: 3, path: "/music/C/Other.aif", fileSize: 30, duration: 300),
            TrackLocation(id: 4, path: "/music/D/Twin.aif", fileSize: 40, duration: 400),
            TrackLocation(id: 5, path: "/music/E/Twin.aif", fileSize: 40, duration: 500),
        ])
        // 1. The same path wins over everything, even a remembered persistent id.
        #expect(matcher.match(path: "/music/A/Song.aif", fileSize: 20, persistentID: "PID-2")
            == TrackMatcher.Match(trackId: 1, reason: .exactPath))
        // 2. A remembered persistent id wins over name and size (which here would pick 3).
        #expect(matcher.match(path: "/elsewhere/Other.aif", fileSize: 30, persistentID: "PID-2")
            == TrackMatcher.Match(trackId: 2, reason: .persistentID))
        // 3. Name and size when they are unique.
        #expect(matcher.match(path: "/elsewhere/Other.aif", fileSize: 30)
            == TrackMatcher.Match(trackId: 3, reason: .nameAndSize))
        // 4. Two files of the same name and size: the length decides.
        #expect(matcher.match(path: "/elsewhere/Twin.aif", fileSize: 40, duration: 500.5)
            == TrackMatcher.Match(trackId: 5, reason: .nameSizeAndDuration))
        #expect(matcher.match(path: "/elsewhere/Twin.aif", fileSize: 40, duration: 100) == nil)
        // 5. A name that is unique in the library, without a size.
        #expect(matcher.match(path: "/elsewhere/Other.aif")
            == TrackMatcher.Match(trackId: 3, reason: .uniqueName))
    }

    @Test func summaryCountsTheNewReasons() {
        let matcher = TrackMatcher(tracks: [
            TrackLocation(id: 1, path: "/music/A/Song.aif", fileSize: 10, duration: 100, persistentID: "PID-1"),
            TrackLocation(id: 2, path: "/music/B/Twin.aif", fileSize: 20, duration: 200),
            TrackLocation(id: 3, path: "/music/C/Twin.aif", fileSize: 20, duration: 300),
        ])
        let (ids, summary) = matcher.matchAll([
            (path: "/moved/Song.aif", fileSize: nil, duration: nil, persistentID: "PID-1"),
            (path: "/elsewhere/Twin.aif", fileSize: 20, duration: 300, persistentID: nil),
        ])
        #expect(ids == [1, 3])
        #expect(summary.persistentID == 1)
        #expect(summary.nameSizeAndDuration == 1)
        #expect(summary.matched == 2)
    }

    @Test func matchingAnExportRemembersItsPersistentIDs() throws {
        let database = try LibraryDatabaseTests.seeded()
        let track = try #require(try database.writer.read { db in
            try Track.fetchOne(db, sql: "SELECT * FROM track WHERE title = 'Come Together'")
        })
        let exported = AppleMusicXMLTrack(location: "file://" + track.path, size: track.fileSize,
                                          persistentID: "PERSIST-1", duration: track.duration)
        let first = try database.matchAppleMusic([exported])
        #expect(first.trackIds == [track.id!])
        #expect(first.summary.exactPath == 1)
        #expect(try database.trackLocations().first { $0.id == track.id }?.persistentID == "PERSIST-1")

        // The next export points at a moved file: the remembered id still finds the song.
        let moved = AppleMusicXMLTrack(location: "file:///Volumes/New/01 Come Together.flac", size: track.fileSize,
                                       persistentID: "PERSIST-1", duration: track.duration)
        let again = try database.matchAppleMusic([moved])
        #expect(again.trackIds == [track.id!])
        #expect(again.summary.persistentID == 1)
    }

    @Test func persistentIDsSurviveInTheLibrary() throws {
        let database = try LibraryDatabaseTests.seeded()
        let ids = try database.trackLocations().prefix(2).map(\.id)
        try database.setAppleMusicPersistentIDs([ids[0]: "AAAA", ids[1]: "BBBB"])
        let locations = try database.trackLocations()
        #expect(locations.first { $0.id == ids[0] }?.persistentID == "AAAA")
        #expect(locations.first { $0.id == ids[1] }?.persistentID == "BBBB")
        // After a move the path is gone, but the id still finds the song.
        let matcher = TrackMatcher(tracks: locations)
        #expect(matcher.match(path: "/moved/away/whatever.aif", persistentID: "BBBB")
            == TrackMatcher.Match(trackId: ids[1], reason: .persistentID))
    }
}
