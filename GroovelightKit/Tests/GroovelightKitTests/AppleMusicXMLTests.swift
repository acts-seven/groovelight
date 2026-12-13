import Foundation
import Testing
@testable import LibraryKit

struct AppleMusicXMLTests {
    static let sample = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple Computer//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Music Folder</key>
        <string>file:///Volumes/Music/</string>
        <key>Tracks</key>
        <dict>
            <key>1</key>
            <dict>
                <key>Track ID</key><integer>1</integer>
                <key>Name</key><string>Loved Song</string>
                <key>Artist</key><string>A &amp; B</string>
                <key>Size</key><integer>1234</integer>
                <key>Favorited</key><true/>
                <key>Location</key><string>file:///Volumes/Old%20Drive/Music/A%20%26%20B/01%20Loved%20Song.aif</string>
            </dict>
            <key>2</key>
            <dict>
                <key>Name</key><string>Plain Song</string>
                <key>Size</key><integer>99</integer>
                <key>Favorited</key><false/>
                <key>Location</key><string>file:///Volumes/Old%20Drive/Music/02%20Plain.mp3</string>
            </dict>
            <key>3</key>
            <dict>
                <key>Name</key><string>No Location</string>
            </dict>
        </dict>
        <key>Playlists</key>
        <array>
            <dict>
                <key>Name</key><string>A playlist</string>
                <key>Playlist ID</key><integer>7</integer>
                <key>Playlist Items</key>
                <array>
                    <dict>
                        <key>Track ID</key><integer>1</integer>
                    </dict>
                </array>
            </dict>
        </array>
    </dict>
    </plist>
    """

    static func writeSample() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("library-\(UUID().uuidString).xml")
        try sample.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func readsEveryTrackAndOnlyRealTracks() throws {
        let url = try Self.writeSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let tracks = try AppleMusicXML.tracks(from: url)
        #expect(tracks.count == 3)
        #expect(tracks.map(\.name) == ["Loved Song", "Plain Song", "No Location"])
        #expect(tracks[0].artist == "A & B")
        #expect(tracks[0].size == 1234)
        #expect(tracks[0].favorited)
        #expect(tracks[1].size == 99)
        #expect(!tracks[1].favorited)
        #expect(tracks[2].location == nil)
    }

    @Test func favoritesKeepOnlyFavoritedTracks() throws {
        let url = try Self.writeSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let favorites = try AppleMusicXML.favorites(from: url)
        #expect(favorites.map(\.name) == ["Loved Song"])
    }

    @Test func legacyLovedAndModernFlagsAreOneLocalImport() throws {
        let url = try Self.writeSample()
        defer { try? FileManager.default.removeItem(at: url) }
        let xml = Self.sample.replacingOccurrences(of: "<key>Favorited</key><true/>", with: "<key>Loved</key><true/>")
            .replacingOccurrences(of: "<key>Favorited</key><false/>",
                                  with: "<key>Favorited</key><false/><key>Loved</key><true/>")
        try xml.write(to: url, atomically: true, encoding: .utf8)
        #expect(try AppleMusicXML.favorites(from: url).map(\.name) == ["Loved Song"])
    }

    @Test func xmlImportAddsOncePreservesDatesAndAccountsForMissingFiles() throws {
        let database = try LibraryDatabaseTests.seeded()
        let songs = try database.trackLocations()
        let old = Date(timeIntervalSince1970: 100)
        let now = Date(timeIntervalSince1970: 200)
        try database.setLoved(true, trackId: songs[0].id, at: old)
        try database.setAppleMusicPersistentIDs([songs[1].id: "KNOWN"])
        let xml = """
        <plist><dict><key>Tracks</key><dict>
        <key>1</key><dict><key>Persistent ID</key><string>KNOWN</string><key>Loved</key><true/></dict>
        <key>2</key><dict><key>Persistent ID</key><string>KNOWN</string><key>Favorited</key><true/></dict>
        <key>3</key><dict><key>Loved</key><true/></dict>
        </dict></dict></plist>
        """
        let url = try Self.writeSample()
        defer { try? FileManager.default.removeItem(at: url) }
        try xml.write(to: url, atomically: true, encoding: .utf8)
        let first = try database.importAppleMusicFavorites(from: url, at: now)
        #expect(first.found == 3 && first.added == 1 && first.unmatched == 1)
        let second = try database.importAppleMusicFavorites(from: url)
        #expect(second.added == 0)
        let favorites = try database.writer.read { try LibraryDatabase.lovedTracks($0) }
        #expect(favorites.first { $0.id == songs[0].id }?.lovedAt == old)
        #expect(favorites.first { $0.id == songs[1].id }?.lovedAt == now)
    }

    @Test func decodesLocationURLs() {
        #expect(AppleMusicXML.filePath(from: "file:///Volumes/Old%20Drive/A%20%26%20B/01%20Song.aif")
                == "/Volumes/Old Drive/A & B/01 Song.aif")
        #expect(AppleMusicXML.filePath(from: "file://localhost/Volumes/X/Y%2BZ.mp3") == "/Volumes/X/Y+Z.mp3")
        // Not a URL escape: left alone.
        #expect(AppleMusicXML.filePath(from: "file:///Volumes/X/100%zz.mp3") == "/Volumes/X/100%zz.mp3")
        // Already a plain path.
        #expect(AppleMusicXML.filePath(from: "/Volumes/X/plain.mp3") == "/Volumes/X/plain.mp3")
    }
}

struct TrackMatcherTests {
    @Test func prefersExactPathThenNameAndSizeThenUniqueName() {
        let matcher = TrackMatcher(tracks: [
            TrackLocation(id: 1, path: "/music/Artist/Album/01 Song.aif", fileSize: 10),
            TrackLocation(id: 2, path: "/music/Other/Album/01 Song.aif", fileSize: 20),
            TrackLocation(id: 3, path: "/music/Unique/Only.wav", fileSize: 30),
        ])
        #expect(matcher.match(path: "/music/Artist/Album/01 Song.aif") == TrackMatcher.Match(trackId: 1, reason: .exactPath))
        // Case and Unicode differences still hit the exact path.
        #expect(matcher.match(path: "/MUSIC/Artist/Album/01 SONG.aif") == TrackMatcher.Match(trackId: 1, reason: .exactPath))
        // Name plus size disambiguates the two "01 Song.aif" files.
        #expect(matcher.match(path: "/elsewhere/01 Song.aif", fileSize: 20) == TrackMatcher.Match(trackId: 2, reason: .nameAndSize))
        // A name that is unique in the library matches without a size.
        #expect(matcher.match(path: "/elsewhere/Only.wav") == TrackMatcher.Match(trackId: 3, reason: .uniqueName))
        // Ambiguous and unknown names are refused, not guessed.
        #expect(matcher.match(path: "/elsewhere/01 Song.aif") == nil)
        #expect(matcher.match(path: "/elsewhere/Unknown.wav") == nil)
    }

    @Test func summaryCountsEachReason() {
        let matcher = TrackMatcher(tracks: [
            TrackLocation(id: 1, path: "/music/A/One.aif", fileSize: 10),
            TrackLocation(id: 2, path: "/music/B/Two.aif", fileSize: 20),
        ])
        let (ids, summary) = matcher.matchAll([
            (path: "/music/A/One.aif", fileSize: nil),
            (path: "/x/Two.aif", fileSize: 20),
            (path: "/x/Two.aif", fileSize: nil),
            (path: "/x/Nope.aif", fileSize: 1),
        ])
        #expect(ids == [1, 2, 2])
        #expect(summary.exactPath == 1)
        #expect(summary.nameAndSize == 1)
        #expect(summary.uniqueName == 1)
        #expect(summary.unmatched == 1)
    }
}

struct AppleMusicDatabaseTests {
    @Test func trackLocationsAndBatchLookups() throws {
        let database = try LibraryDatabaseTests.seeded()
        let locations = try database.trackLocations()
        #expect(locations.count == 6)
        #expect(locations.allSatisfy { $0.id > 0 && $0.fileSize > 0 })

        let path = locations[0].path
        let found = try database.trackIds(forPaths: [path, "/music/Missing.mp3", path])
        #expect(found.count == 1)
        #expect(found[path] == locations[0].id)
    }

    @Test func lovedPathsFollowSetLoved() throws {
        let database = try LibraryDatabaseTests.seeded()
        let ids = try database.trackLocations().prefix(2).map(\.id)
        try database.setLoved(true, trackIds: Array(ids))
        let loved = try database.writer.read { try LibraryDatabase.lovedTracks($0) }
        #expect(loved.count == 2)
        #expect(Set(loved.compactMap(\.id)) == Set(ids))
        #expect(try Set(loved.map { try database.path(forTrackId: $0.id!)! })
                == Set(ids.map { try database.path(forTrackId: $0)! }))
    }
}
