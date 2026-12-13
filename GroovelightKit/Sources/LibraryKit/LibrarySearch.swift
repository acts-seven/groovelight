import Foundation
import GRDB

/// Everything in the library matching a search, by category.
public struct LibrarySearchResults: Sendable {
    public var artists: [ArtistSummary] = []
    public var albums: [AlbumSummary] = []
    public var songs: [Track] = []
    /// People from the album credits (musicians, producers, engineers, studios) who are not library artists.
    public var people: [CreditedPerson] = []

    public init() {}

    public var isEmpty: Bool { artists.isEmpty && albums.isEmpty && songs.isEmpty && people.isEmpty }
}

/// A person from the credits matching a search, with what they did.
public struct CreditedPerson: Hashable, Sendable, Identifiable {
    public var person: CreditPerson
    /// Their roles, most frequent first.
    public var roles: [String]
    public var albumCount: Int

    public var id: String { person.artistId ?? "name:" + person.name.lowercased() }
}

/// Word prefix matching that ignores case, accents and punctuation: every word of the query must start a word of the
/// text ("beat yel" matches "Yellow Submarine" by "The Beatles", "acdc" does not match "AC/DC" but "ac dc" does).
public struct SearchMatcher: Sendable {
    public let words: [String]
    private let phrase: String

    public init(_ query: String) {
        words = Self.words(query)
        phrase = words.joined(separator: " ")
    }

    public var isEmpty: Bool { words.isEmpty }

    /// Lower is better: 0 exact, 1 the text starts with the query, 2 every query word starts a word of the text. Nil when
    /// some query word matches nothing.
    public func score(_ text: String) -> Int? {
        score(words: Self.words(text))
    }

    fileprivate func score(words textWords: [String]) -> Int? {
        guard !words.isEmpty, words.allSatisfy({ word in textWords.contains { $0.hasPrefix(word) } }) else { return nil }
        let joined = textWords.joined(separator: " ")
        if joined == phrase { return 0 }
        if joined.hasPrefix(phrase) { return 1 }
        return 2
    }

    static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }
}

/// A snapshot of the grouped metadata needed across keystrokes. Observe its initializer so changes to the
/// selected columns replace the snapshot. Song rows and full-text scores always come from the current read.
public final class LibrarySearchIndex: Sendable {
    private struct Entry<Item: Sendable>: Sendable {
        let item: Item
        let words: [String]
        let combined: [String]?

        init(_ item: Item, title: String, artist: String? = nil) {
            self.item = item
            let words = SearchMatcher.words(title)
            self.words = words
            combined = artist.map { words + SearchMatcher.words($0) }
        }
    }

    private let artists: [Entry<ArtistSummary>]
    private let albums: [Entry<AlbumSummary>]
    private let people: [Entry<CreditedPerson>]

    public init(_ db: Database) throws {
        artists = try LibraryDatabase.artists(db).map { Entry($0, title: $0.name) }
        albums = try LibraryDatabase.albums(db, sort: .artist).map { Entry($0, title: $0.title, artist: $0.artist) }
        people = try LibraryDatabase.creditedPeople(db).map { Entry($0, title: $0.person.name) }
    }

    public func search(_ db: Database, query: String, limit: Int = 300) throws -> LibrarySearchResults {
        let matcher = SearchMatcher(query)
        guard !matcher.isEmpty, limit > 0 else { return LibrarySearchResults() }
        var results = LibrarySearchResults()
        results.artists = ranked(artists, matcher: matcher, limit: limit)
        results.albums = ranked(albums, matcher: matcher, limit: limit)
        results.songs = try LibraryDatabase.searchSongs(db, matcher: matcher, limit: limit)
        let artistNames = Set(results.artists.map { $0.name.lowercased() })
        results.people = ranked(people, matcher: matcher, limit: limit) { person in
            !artistNames.contains(person.person.name.lowercased())
        }
        return results
    }

    /// Scores 0–2 are title matches. Scores 3–5 include the album artist. Keeping the first N of
    /// each score preserves original order for ties without collecting and sorting every matching row.
    private func ranked<T: Sendable>(_ entries: [Entry<T>], matcher: SearchMatcher, limit: Int,
                                     include: (T) -> Bool = { _ in true }) -> [T] {
        var buckets = Array(repeating: [T](), count: 6)
        for entry in entries {
            let rank = matcher.score(words: entry.words)
                ?? entry.combined.flatMap { matcher.score(words: $0) }.map { $0 + 3 }
            guard let rank, buckets[rank].count < limit, include(entry.item) else { continue }
            buckets[rank].append(entry.item)
            if buckets[0].count == limit { break }
        }
        return Array(buckets.joined().prefix(limit))
    }
}

extension LibraryDatabase {
    /// Artists, albums, songs and credited people matching the query, best matches first in each category.
    public static func search(_ db: Database, query: String, limit: Int = 300) throws -> LibrarySearchResults {
        guard limit > 0, !SearchMatcher(query).isEmpty else { return LibrarySearchResults() }
        return try LibrarySearchIndex(db).search(db, query: query, limit: limit)
    }

    public static func searchSongs(_ db: Database, query: String, limit: Int = 300) throws -> [Track] {
        let matcher = SearchMatcher(query)
        guard !matcher.isEmpty, limit > 0 else { return [] }
        return try searchSongs(db, matcher: matcher, limit: limit)
    }

    /// Songs by full-text search, a title match weighing most.
    fileprivate static func searchSongs(_ db: Database, matcher: SearchMatcher, limit: Int) throws -> [Track] {
        let pattern = matcher.words.map { "\"\($0)\"*" }.joined(separator: " ")
        // Columns: title, artist, album, albumArtist, composer, genre.
        return try Track.fetchAll(db, sql: """
            SELECT track.* FROM track
            JOIN track_ft ON track_ft.rowid = track.id AND track_ft MATCH ?
            ORDER BY bm25(track_ft, 10.0, 4.0, 3.0, 3.0, 2.0, 1.0)
            LIMIT ?
            """, arguments: [pattern, limit])
    }

    /// Everyone in the credits, one entry per person (by MusicBrainz id, or by name without one).
    fileprivate static func creditedPeople(_ db: Database) throws -> [CreditedPerson] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT MIN(name) AS name, artistId, COUNT(DISTINCT albumKey) AS albumCount, GROUP_CONCAT(roles, char(10)) AS roles
            FROM creditIndex
            GROUP BY COALESCE(artistId, 'name:' || nameKey)
            """)
        return rows.map { row in
            var counts: [String: Int] = [:]
            for role in ((row["roles"] as String?) ?? "").split(separator: "\n") { counts[String(role), default: 0] += 1 }
            let roles = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
            return CreditedPerson(person: CreditPerson(name: row["name"], artistId: row["artistId"]), roles: roles,
                                  albumCount: row["albumCount"])
        }
    }
}
