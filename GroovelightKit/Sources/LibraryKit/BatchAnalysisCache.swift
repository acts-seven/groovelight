import Foundation
import GRDB

/// A disposable sidecar. Bump the suffix when the detector, overview or schema becomes incompatible.
/// Opening an older library for a batch must never run the app's migrations or update user edits.
public struct BatchAnalysisCache: Sendable {
    private let database: DatabaseQueue

    package static func location(for library: URL) -> URL {
        library.deletingPathExtension().appendingPathExtension("analysis-v1.sqlite")
    }

    private static func readOnly(_ url: URL) throws -> DatabaseQueue {
        var configuration = Configuration()
        configuration.readonly = true
        configuration.busyMode = .timeout(5)
        return try DatabaseQueue(path: url.path, configuration: configuration)
    }

    package struct Song: FetchableRecord, Decodable, Sendable {
        package let id: Int64
        package let path: String
        package let startTime: Double?
        package let endTime: Double?
        package let fileSize: Int64
        package let duration: Double

        package func fingerprint() throws -> Fingerprint {
            try Fingerprint(url: URL(fileURLWithPath: path, isDirectory: false), start: startTime, end: endTime)
        }
    }

    package static func tracks(libraryURL: URL) throws -> [Song] {
        try readOnly(libraryURL).read { db in
            let hasLocks = try db.columns(in: "track").contains { $0.name == "gridLocked" }
            return try Song.fetchAll(db, sql: """
                SELECT id, COALESCE(audioPath, path) AS path, startTime, endTime,
                       COALESCE(fileSize, 0) AS fileSize, COALESCE(duration, 0) AS duration
                FROM track \(hasLocks ? "WHERE COALESCE(gridLocked, 0) = 0" : "")
                ORDER BY COALESCE(audioPath, path), startTime, id
                """)
        }
    }

    package struct Fingerprint: Equatable, Sendable {
        package let url: URL
        package let bytes: Int64
        private let modified: Double
        private let inode: Int64
        private let start: Double
        private let end: Double

        fileprivate init(url: URL, start: Double?, end: Double?) throws {
            guard (start ?? 0).isFinite, (start ?? 0) >= 0,
                  end.map({ $0.isFinite && $0 > (start ?? 0) }) ?? true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            self.url = url.standardizedFileURL
            let file = try FileManager.default.attributesOfItem(atPath: self.url.path)
            guard file[.type] as? FileAttributeType == .typeRegular,
                  let size = file[.size] as? NSNumber, let date = file[.modificationDate] as? Date else {
                throw CocoaError(.fileReadUnknown)
            }
            bytes = size.int64Value
            modified = date.timeIntervalSince1970
            inode = (file[.systemFileNumber] as? NSNumber)?.int64Value ?? 0
            self.start = start ?? -1
            self.end = end ?? -1
        }

        fileprivate var arguments: StatementArguments {
            [url.path, start, end, bytes, modified, inode]
        }

        fileprivate func sameSource(as other: Self) -> Bool {
            url == other.url && bytes == other.bytes && modified == other.modified && inode == other.inode
        }
    }

    /// Sorted CUE entries may refer to different regions of one album. Only the original
    /// file data is shared. Each region still gets its own decoder, analysis and cache key.
    package struct CueBuffer {
        private var staged: (key: Fingerprint, data: Data)?

        package init() {}

        package mutating func read(_ key: Fingerprint, keep: Bool, load: () throws -> Data) rethrows -> Data {
            let data: Data
            if let previous = staged, previous.key.sameSource(as: key) {
                data = previous.data
            } else {
                staged = nil
                data = try load()
            }
            staged = keep ? (key, data) : nil
            return data
        }
    }

    package init(libraryURL: URL) throws {
        var configuration = Configuration()
        configuration.journalMode = .wal
        configuration.busyMode = .timeout(5)
        database = try DatabaseQueue(path: Self.location(for: libraryURL).path, configuration: configuration)
        try database.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS song (
                    path TEXT NOT NULL, start REAL NOT NULL, end REAL NOT NULL,
                    bytes INTEGER NOT NULL, modified REAL NOT NULL, inode INTEGER NOT NULL,
                    analysis BLOB NOT NULL, overview BLOB NOT NULL,
                    PRIMARY KEY (path, start, end)
                )
                """)
        }
    }

    private static let predicate = "path=? AND start=? AND end=? AND bytes=? AND modified=? AND inode=?"

    package func contains(_ key: Fingerprint) throws -> Bool {
        try database.read { db in
            let lookup = try db.cachedStatement(sql: "SELECT analysis, overview FROM song WHERE \(Self.predicate)")
            guard let row = try Row.fetchOne(lookup, arguments: key.arguments) else { return false }
            // A restart must also repair invalid payloads. Never re-read source audio to check a hit.
            return (try? JSONDecoder().decode(AudioAnalysis.self, from: row["analysis"])) != nil
                && SourceWaveform.decodeOverview(row["overview"]) != nil
        }
    }

    package func save(_ key: Fingerprint, analysis: AudioAnalysis, overview: Data) throws {
        var summary = analysis
        summary.windows = nil // Detailed diagnostic windows are only useful in the single-file pilot.
        let encoded = try JSONEncoder().encode(summary)
        try database.write { db in
            let upsert = try db.cachedStatement(sql: """
                INSERT INTO song(path,start,end,bytes,modified,inode,analysis,overview) VALUES(?,?,?,?,?,?,?,?)
                ON CONFLICT(path,start,end) DO UPDATE SET bytes=excluded.bytes, modified=excluded.modified,
                    inode=excluded.inode, analysis=excluded.analysis, overview=excluded.overview
                """)
            try upsert.execute(arguments: key.arguments + [encoded, overview])
        }
    }

    private static func load(_ column: String, libraryURL: URL, url: URL, start: Double?, end: Double?) throws -> Data? {
        let sidecar = location(for: libraryURL)
        guard FileManager.default.fileExists(atPath: sidecar.path) else { return nil }
        let key = try Fingerprint(url: url, start: start, end: end)
        return try readOnly(sidecar).read { db in
            try Data.fetchOne(db, sql: "SELECT \(column) FROM song WHERE \(predicate)", arguments: key.arguments)
        }
    }

    public static func analysis(libraryURL: URL, url: URL, start: Double?, end: Double?) throws -> AudioAnalysis? {
        try load("analysis", libraryURL: libraryURL, url: url, start: start, end: end)
            .map { try JSONDecoder().decode(AudioAnalysis.self, from: $0) }
    }

    public static func overview(libraryURL: URL, url: URL, start: Double?, end: Double?) throws -> SourceWaveform? {
        try load("overview", libraryURL: libraryURL, url: url, start: start, end: end)
            .flatMap(SourceWaveform.decodeOverview)
    }
}
