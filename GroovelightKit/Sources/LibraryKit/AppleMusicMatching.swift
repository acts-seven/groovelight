import Foundation
import GRDB

/// Where one local track lives: the identity used when exchanging favourites with Apple Music.
public struct TrackLocation: Sendable, Equatable {
    public let id: Int64
    public let path: String
    public let fileSize: Int64

    public init(id: Int64, path: String, fileSize: Int64) {
        self.id = id
        self.path = path
        self.fileSize = fileSize
    }
}

/// Matches an exported Apple Music track to a local one, surviving a volume move or a folder reshuffle.
///
/// Exact path first, then file name plus size, then a file name that is unique in the library.
/// A match is only taken when it is unambiguous: two \`Intro.aif\` files never silently map to each other.
public struct TrackMatcher: Sendable {
    public enum Reason: Sendable, Equatable {
        case exactPath
        case nameAndSize
        case uniqueName
    }

    public struct Match: Sendable, Equatable {
        public let trackId: Int64
        public let reason: Reason
    }

    public struct Summary: Sendable, Equatable {
        public var exactPath = 0
        public var nameAndSize = 0
        public var uniqueName = 0
        public var unmatched = 0
        public var matched: Int { exactPath + nameAndSize + uniqueName }
        public init() {}
    }

    private var idsByPath: [String: [Int64]] = [:]
    private var idsByNameAndSize: [String: [Int64]] = [:]
    private var idsByName: [String: [Int64]] = [:]

    public init(tracks: [TrackLocation]) {
        for track in tracks {
            let path = Self.normalizedPath(track.path)
            idsByPath[path, default: []].append(track.id)
            let name = Self.fileName(track.path)
            idsByNameAndSize[name + "\u{0}" + String(track.fileSize), default: []].append(track.id)
            idsByName[name, default: []].append(track.id)
        }
    }

    public func match(path: String, fileSize: Int64? = nil) -> Match? {
        if let id = Self.unique(idsByPath[Self.normalizedPath(path)]) {
            return Match(trackId: id, reason: .exactPath)
        }
        let name = Self.fileName(path)
        if let fileSize, let id = Self.unique(idsByNameAndSize[name + "\u{0}" + String(fileSize)]) {
            return Match(trackId: id, reason: .nameAndSize)
        }
        if let id = Self.unique(idsByName[name]) {
            return Match(trackId: id, reason: .uniqueName)
        }
        return nil
    }

    /// Matches many tracks and counts how each one resolved.
    public func matchAll(_ incoming: [(path: String, fileSize: Int64?)]) -> (trackIds: [Int64], summary: Summary) {
        var ids: [Int64] = []
        var summary = Summary()
        for item in incoming {
            guard let match = match(path: item.path, fileSize: item.fileSize) else {
                summary.unmatched += 1
                continue
            }
            switch match.reason {
            case .exactPath: summary.exactPath += 1
            case .nameAndSize: summary.nameAndSize += 1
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
    /// Every track's id, path and size in one read: the index the matcher is built from.
    func trackLocations() throws -> [TrackLocation] {
        try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, path, fileSize FROM track").map {
                TrackLocation(id: $0["id"], path: $0["path"], fileSize: $0["fileSize"])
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

    /// The path of one local track, for writing a favourite back to Apple Music.
    func path(forTrackId id: Int64) throws -> String? {
        try writer.read { db in
            try String.fetchOne(db, sql: "SELECT path FROM track WHERE id = ?", arguments: [id])
        }
    }

    /// All local paths, used to match an exported library after a volume move or a folder reshuffle.
    func allTrackPaths() throws -> [String] {
        try writer.read { db in try String.fetchAll(db, sql: "SELECT path FROM track") }
    }

    /// Paths of all loved tracks, for mirroring favourites back to Apple Music in one pass.
    func lovedTrackPaths() throws -> [String] {
        try writer.read { db in try String.fetchAll(db, sql: "SELECT path FROM track WHERE isLoved = 1") }
    }
}
