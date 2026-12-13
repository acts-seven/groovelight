import Foundation
import GRDB

/// Where one local track lives: the identity used when exchanging favourites with Apple Music.
public struct TrackLocation: Sendable, Equatable {
    public let id: Int64
    public let path: String
    public let fileSize: Int64
    /// Length in seconds, to tell apart files with the same name and size.
    public let duration: Double?
    /// Music.app's persistent id, kept from an earlier export that matched this song.
    public let persistentID: String?

    public init(id: Int64, path: String, fileSize: Int64, duration: Double? = nil, persistentID: String? = nil) {
        self.id = id
        self.path = path
        self.fileSize = fileSize
        self.duration = duration
        self.persistentID = persistentID
    }
}

/// Matches an exported Apple Music track to a local one, surviving a volume move or a folder reshuffle.
///
/// Exact path first, then the Music.app persistent id kept from an earlier match, then file name plus size
/// (told apart by length when several share it), then a file name that is unique in the library.
/// A match is only taken when it is unambiguous: two \`Intro.aif\` files never silently map to each other.
public struct TrackMatcher: Sendable {
    public enum Reason: Sendable, Equatable {
        case exactPath
        /// The same Music.app persistent id, remembered from an earlier match.
        case persistentID
        case nameAndSize
        /// Same name and size, told apart by length.
        case nameSizeAndDuration
        case uniqueName
    }

    public struct Match: Sendable, Equatable {
        public let trackId: Int64
        public let reason: Reason
    }

    public struct Summary: Sendable, Equatable {
        public var exactPath = 0
        public var persistentID = 0
        public var nameAndSize = 0
        public var nameSizeAndDuration = 0
        public var uniqueName = 0
        public var unmatched = 0
        public var matched: Int { exactPath + persistentID + nameAndSize + nameSizeAndDuration + uniqueName }
        public init() {}
    }

    private var idsByPath: [String: [Int64]] = [:]
    private var idsByPersistentID: [String: [Int64]] = [:]
    private var idsByNameAndSize: [String: [Int64]] = [:]
    private var idsByName: [String: [Int64]] = [:]
    private var durationByID: [Int64: Double] = [:]

    public init(tracks: [TrackLocation]) {
        for track in tracks {
            let path = Self.normalizedPath(track.path)
            idsByPath[path, default: []].append(track.id)
            let name = Self.fileName(track.path)
            idsByNameAndSize[name + "\u{0}" + String(track.fileSize), default: []].append(track.id)
            idsByName[name, default: []].append(track.id)
            if let persistentID = track.persistentID, !persistentID.isEmpty {
                idsByPersistentID[persistentID, default: []].append(track.id)
            }
            if let duration = track.duration { durationByID[track.id] = duration }
        }
    }

    /// The best match, in order: the same path, the same Music.app persistent id, the same file name and size,
    /// the same name and size told apart by length, then a file name that is unique in the library.
    public func match(path: String, fileSize: Int64? = nil, duration: Double? = nil,
                      persistentID: String? = nil) -> Match? {
        if let id = Self.unique(idsByPath[Self.normalizedPath(path)]) {
            return Match(trackId: id, reason: .exactPath)
        }
        // A song matched before keeps its id across a volume move or a rename.
        if let persistentID, !persistentID.isEmpty, let id = Self.unique(idsByPersistentID[persistentID]) {
            return Match(trackId: id, reason: .persistentID)
        }
        let name = Self.fileName(path)
        if let fileSize {
            let candidates = idsByNameAndSize[name + "\u{0}" + String(fileSize)] ?? []
            if let id = Self.unique(candidates) {
                return Match(trackId: id, reason: .nameAndSize)
            }
            // Several files of that name and size: the length tells them apart.
            if candidates.count > 1, let duration {
                let close = candidates.filter { candidate in
                    guard let stored = durationByID[candidate] else { return false }
                    return abs(stored - duration) <= 2
                }
                if let id = Self.unique(close) {
                    return Match(trackId: id, reason: .nameSizeAndDuration)
                }
            }
        }
        if let id = Self.unique(idsByName[name]) {
            return Match(trackId: id, reason: .uniqueName)
        }
        return nil
    }

    /// Matches many tracks and counts how each one resolved.
    public func matchAll(_ incoming: [(path: String, fileSize: Int64?)]) -> (trackIds: [Int64], summary: Summary) {
        matchAll(incoming.map { (path: $0.path, fileSize: $0.fileSize, duration: nil, persistentID: nil) })
    }

    /// Matches many tracks, with their length and Music.app id when known, and counts how each one resolved.
    public func matchAll(_ incoming: [(path: String, fileSize: Int64?, duration: Double?, persistentID: String?)])
        -> (trackIds: [Int64], summary: Summary) {
        var ids: [Int64] = []
        var summary = Summary()
        for item in incoming {
            guard let match = match(path: item.path, fileSize: item.fileSize, duration: item.duration,
                                    persistentID: item.persistentID) else {
                summary.unmatched += 1
                continue
            }
            switch match.reason {
            case .exactPath: summary.exactPath += 1
            case .persistentID: summary.persistentID += 1
            case .nameAndSize: summary.nameAndSize += 1
            case .nameSizeAndDuration: summary.nameSizeAndDuration += 1
            case .uniqueName: summary.uniqueName += 1
            }
            ids.append(match.trackId)
        }
        return (ids, summary)
    }

    /// Case- and Unicode-normalisation-insensitive, so an HFS+ name and the same name on APFS agree.
    public static func normalizedPath(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    public static func fileName(_ path: String) -> String {
        normalizedPath((path as NSString).lastPathComponent)
    }

    private static func unique(_ ids: [Int64]?) -> Int64? {
        guard let ids, ids.count == 1 else { return nil }
        return ids[0]
    }
}

public extension LibraryDatabase {
    /// Parse and index before starting the transaction so the player can write during long imports.
    /// A missing file location can still match a previously seen ID.
    func importAppleMusicFavorites(from url: URL, at date: Date = .now) throws
        -> (found: Int, added: Int, unmatched: Int) {
        let favorites = try AppleMusicXML.favorites(from: url)
        guard !favorites.isEmpty else { return (0, 0, 0) }
        let matcher = TrackMatcher(tracks: try trackLocations())
        var unmatched = 0
        var matches: [Int64: AppleMusicXMLTrack] = [:]
        for entry in favorites {
            guard let match = matcher.match(path: entry.filePath ?? "", fileSize: entry.size,
                                            duration: entry.duration, persistentID: entry.persistentID) else {
                unmatched += 1
                continue
            }
            if matches[match.trackId]?.persistentID == nil { matches[match.trackId] = entry }
        }
        let added = try writer.write { db in
            let love = try db.makeStatement(sql: """
                UPDATE track SET isLoved = 1, lovedAt = ? WHERE id = ? AND isLoved = 0
                """)
            let remember = try db.makeStatement(sql: """
                UPDATE track SET appleMusicPersistentID = ? WHERE id = ? AND appleMusicPersistentID IS NULL
                """)
            var count = 0
            for (id, entry) in matches {
                try love.execute(arguments: [date, id])
                count += db.changesCount
                if let identity = entry.persistentID, !identity.isEmpty {
                    try remember.execute(arguments: [identity, id])
                }
            }
            return count
        }
        return (favorites.count, added, unmatched)
    }

    /// Matches an Apple Music export to the library and remembers each matched song's persistent id, so the next
    /// export still finds it after a move (the export's own paths go stale). Returns the matched local ids and how
    /// each track resolved.
    @discardableResult
    func matchAppleMusic(_ tracks: [AppleMusicXMLTrack]) throws -> (trackIds: [Int64], summary: TrackMatcher.Summary) {
        let matcher = TrackMatcher(tracks: try trackLocations())
        let incoming = tracks.compactMap { track in
            track.filePath.map { (path: $0, fileSize: track.size, duration: track.duration, persistentID: track.persistentID) }
        }
        let (ids, summary) = matcher.matchAll(incoming)
        var persistentIDs: [Int64: String] = [:]
        for item in incoming {
            guard let persistentID = item.persistentID,
                  let match = matcher.match(path: item.path, fileSize: item.fileSize, duration: item.duration,
                                            persistentID: persistentID) else { continue }
            persistentIDs[match.trackId] = persistentID
        }
        try setAppleMusicPersistentIDs(persistentIDs)
        return (ids, summary)
    }

    /// Every track's id, path and size in one read: the index the matcher is built from.
    func trackLocations() throws -> [TrackLocation] {
        try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, path, fileSize, duration, appleMusicPersistentID FROM track").map {
                TrackLocation(id: $0["id"], path: $0["path"], fileSize: $0["fileSize"], duration: $0["duration"],
                              persistentID: $0["appleMusicPersistentID"])
            }
        }
    }

    /// Maps file paths to local track ids. Missing paths are simply absent from the result.
    /// Reads in chunks of 500, one query each, instead of one query per path.
    func trackIds(forPaths paths: [String]) throws -> [String: Int64] {
        guard !paths.isEmpty else { return [:] }
        var unique: [String] = []
        var seen = Set<String>()
        for path in paths where seen.insert(path).inserted { unique.append(path) }
        return try writer.read { db in
            var result: [String: Int64] = [:]
            for start in stride(from: 0, to: unique.count, by: 500) {
                let chunk = Array(unique[start..<min(start + 500, unique.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let rows = try Row.fetchAll(db, sql: "SELECT id, path FROM track WHERE path IN (\(placeholders))",
                                             arguments: StatementArguments(chunk))
                for row in rows { result[row["path"]] = row["id"] }
            }
            return result
        }
    }

    /// The local file path for a library entry.
    func path(forTrackId id: Int64) throws -> String? {
        try writer.read { db in
            try String.fetchOne(db, sql: "SELECT path FROM track WHERE id = ?", arguments: [id])
        }
    }

    /// All local paths, used to match an exported library after a volume move or a folder reshuffle.
    func allTrackPaths() throws -> [String] {
        try writer.read { db in try String.fetchAll(db, sql: "SELECT path FROM track") }
    }

    /// Loved tracks with what Music can be searched by: the persistent id the import remembered (exact), and the
    /// title plus byte size for songs it never saw.
    func lovedTrackAppleMusicIdentities() throws -> [(persistentID: String?, title: String, fileSize: Int64)] {
        try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT appleMusicPersistentID, title, fileSize FROM track WHERE isLoved = 1").map {
                (persistentID: $0["appleMusicPersistentID"], title: $0["title"], fileSize: $0["fileSize"])
            }
        }
    }
}
