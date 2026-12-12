import Foundation

/// How many times each song has failed to be measured, kept across launches next to the library.
///
/// A song that keeps failing is put aside ("dead") after `attemptLimit` attempts instead of being retried
/// forever, and a later success takes it back out. This is the dead-letter book: the library database only
/// has one failure date per song, so the attempt count lives here (a `tempoFailureCount` column would be
/// the cleaner home for it).
public struct TempoRetryLedger: Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var id: Int64
        public var attempts: Int
        public var reason: String?
        public var lastAttemptAt: Date

        public init(id: Int64, attempts: Int, reason: String? = nil, lastAttemptAt: Date = .now) {
            self.id = id
            self.attempts = attempts
            self.reason = reason
            self.lastAttemptAt = lastAttemptAt
        }
    }

    /// How many failures put a song aside.
    public static let attemptLimit = 3

    private var byId: [Int64: Entry] = [:]

    public init() {}

    public var isEmpty: Bool { byId.isEmpty }

    /// Songs with at least one failure on record.
    public var count: Int { byId.count }

    /// Entries with at least one failure, by song id.
    public var allEntries: [Entry] { byId.values.sorted { $0.id < $1.id } }

    /// Songs that have used up their attempts.
    public var deadIds: Set<Int64> { Set(byId.values.filter { $0.attempts >= Self.attemptLimit }.map(\.id)) }

    public func entry(for id: Int64) -> Entry? { byId[id] }

    public func attempts(for id: Int64) -> Int { byId[id]?.attempts ?? 0 }

    public func isDead(_ id: Int64) -> Bool { attempts(for: id) >= Self.attemptLimit }

    /// Records a failed attempt and returns the song's attempt count after it (1-based).
    @discardableResult
    public mutating func recordFailure(_ id: Int64, reason: String?, at date: Date = .now) -> Int {
        var entry = byId[id] ?? Entry(id: id, attempts: 0, lastAttemptAt: date)
        entry.attempts += 1
        entry.reason = reason
        entry.lastAttemptAt = date
        byId[id] = entry
        return entry.attempts
    }

    /// Forgets a song's failures: it was measured.
    public mutating func recordSuccess(_ id: Int64) {
        byId[id] = nil
    }

    /// Forgets one song (the user asked for it to be tried again).
    public mutating func forget(_ id: Int64) {
        byId[id] = nil
    }

    public mutating func removeAll() {
        byId.removeAll()
    }
}

extension TempoRetryLedger: Codable {
    public init(from decoder: Decoder) throws {
        let entries = try [Entry](from: decoder)
        byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    }

    public func encode(to encoder: Encoder) throws {
        try allEntries.encode(to: encoder)
    }
}

public extension TempoRetryLedger {
    /// Reads the ledger, or an empty one when there is none (or it is unreadable: retries are a hint, not data).
    static func load(from url: URL) -> TempoRetryLedger {
        guard let data = try? Data(contentsOf: url),
              let ledger = try? JSONDecoder().decode(TempoRetryLedger.self, from: data) else {
            return TempoRetryLedger()
        }
        return ledger
    }

    /// Writes the ledger beside the library, atomically.
    func save(to url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
