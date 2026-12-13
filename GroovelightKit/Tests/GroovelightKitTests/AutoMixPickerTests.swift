import BeatKit
import Foundation
import GRDB
import Testing
@testable import LibraryKit

/// Deterministic generator, so the weighted pick can be checked.
struct AutoMixSeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

struct AutoMixPickerTests {
    static let now = Date(timeIntervalSince1970: 1_700_000_000)
    static let am = MusicalKey(tonic: 9, isMinor: true) // 8A
    static let em = MusicalKey(tonic: 4, isMinor: true) // 9A, one step round the wheel
    static let fMinor = MusicalKey(tonic: 5, isMinor: true) // 4A, as far from 8A as the wheel goes

    static func song(_ id: Int64, bpm: Double = 120, key: MusicalKey? = nil, genre: String? = "House",
                     loudness: Double? = -10, artist: String = "Someone", lastPlayedAt: Date? = nil) -> AutoMixCandidate {
        AutoMixCandidate(id: id, bpm: bpm, key: key, genre: genre, year: 2020, loudness: loudness,
                         artist: artist, playCount: 3, lastPlayedAt: lastPlayedAt)
    }

    static func step(_ current: AutoMixCandidate, _ candidate: AutoMixCandidate, recentArtist: String? = "Previous",
                     genreChanges: Int = 0, playedWithin: TimeInterval = 1800) -> AutoMixPicker.Step {
        AutoMixPicker.step(from: current, to: candidate, recentArtist: recentArtist,
                           genreChangesInLastSongs: genreChanges, now: now, playedWithin: playedWithin)
    }

    // MARK: - Tempo

    @Test func rejectsATempoThatCannotBeStretched() {
        let current = Self.song(1, bpm: 120, key: Self.am)
        let tooFast = Self.step(current, Self.song(2, bpm: 150, key: Self.am))
        #expect(tooFast.tempoRatio > 1 + MixPlanner.maxStretch)
        #expect(AutoMixPicker.score(tooFast) == nil)

        let tooSlow = Self.step(current, Self.song(3, bpm: 100, key: Self.am))
        #expect(AutoMixPicker.score(tooSlow) == nil)

        // Just inside the stretch limit is fine (126 against 120 is a 5% stretch, inside the default 6%).
        #expect(AutoMixPicker.score(Self.step(current, Self.song(4, bpm: 126, key: Self.am))) != nil)

        // The same song an octave down is the same tempo once folded.
        let halfTime = Self.step(current, Self.song(5, bpm: 60, key: Self.am))
        #expect(abs(halfTime.tempoRatio - 1) < 1e-9)
        #expect(AutoMixPicker.score(halfTime) != nil)

        // A song with no usable tempo can never be mixed.
        #expect(AutoMixPicker.score(Self.step(current, Self.song(6, bpm: 0, key: Self.am))) == nil)
        #expect(AutoMixPicker.score(Self.step(Self.song(7, bpm: 0, key: Self.am), Self.song(8, bpm: 120, key: Self.am))) == nil)
    }

    // MARK: - Key

    @Test func acceptsOneStepRoundTheCamelotWheelAndRejectsFourOrMore() throws {
        let current = Self.song(1, bpm: 120, key: Self.am)
        let oneStep = Self.step(current, Self.song(2, bpm: 120, key: Self.em))
        #expect(oneStep.keySteps == 1)
        let oneStepScore = try #require(AutoMixPicker.score(oneStep))

        // The same key costs nothing.
        let identical = Self.step(current, Self.song(3, bpm: 120, key: Self.am))
        #expect(identical.keySteps == 0)
        #expect(try #require(AutoMixPicker.score(identical)) < oneStepScore)

        // The furthest apart two keys can be on the wheel still scores, heavily penalised.
        let incompatible = Self.step(current, Self.song(4, bpm: 120, key: Self.fMinor))
        #expect(incompatible.keySteps == 3)
        #expect(try #require(AutoMixPicker.score(incompatible)) > oneStepScore)

        // Four steps or more is never picked.
        var tooFar = oneStep
        tooFar.keySteps = 4
        #expect(AutoMixPicker.score(tooFar) == nil)
        tooFar.keySteps = 6
        #expect(AutoMixPicker.score(tooFar) == nil)
    }

    @Test func anUnknownKeyIsNotAHarmonicJump() {
        let current = Self.song(1, bpm: 120, key: Self.am)
        #expect(Self.step(current, Self.song(2, bpm: 120, key: nil)).keySteps == 0)
        #expect(Self.step(Self.song(3, bpm: 120, key: nil), Self.song(4, bpm: 120, key: Self.em)).keySteps == 0)
        #expect(AutoMixPicker.score(Self.step(current, Self.song(2, bpm: 120, key: nil))) != nil)
    }

    // MARK: - Artist, genre, energy, recency

    @Test func rejectsTheSameArtistAsThePreviousSong() {
        let current = Self.song(1, bpm: 120, key: Self.am)
        let sameArtist = Self.step(current, Self.song(2, bpm: 120, key: Self.am, artist: "The Beatles"),
                                   recentArtist: "the beatles")
        #expect(sameArtist.sameArtist)
        #expect(AutoMixPicker.score(sameArtist) == nil)

        let other = Self.step(current, Self.song(3, bpm: 120, key: Self.am, artist: "Radiohead"), recentArtist: "The Beatles")
        #expect(!other.sameArtist)
        #expect(AutoMixPicker.score(other) != nil)

        // No previous artist to avoid.
        let none = Self.step(current, Self.song(4, bpm: 120, key: Self.am, artist: "The Beatles"), recentArtist: nil)
        #expect(!none.sameArtist)
        #expect(AutoMixPicker.score(none) != nil)
    }

    @Test func rejectsASongPlayedMinutesAgoAndAcceptsOnePlayedHoursAgo() {
        let current = Self.song(1, bpm: 120, key: Self.am)
        let fiveMinutesAgo = Self.step(current, Self.song(2, bpm: 120, key: Self.am,
                                                         lastPlayedAt: Self.now.addingTimeInterval(-300)))
        #expect(fiveMinutesAgo.recentlyPlayed)
        #expect(AutoMixPicker.score(fiveMinutesAgo) == nil)

        let threeHoursAgo = Self.step(current, Self.song(3, bpm: 120, key: Self.am,
                                                         lastPlayedAt: Self.now.addingTimeInterval(-3 * 3600)))
        #expect(!threeHoursAgo.recentlyPlayed)
        #expect(AutoMixPicker.score(threeHoursAgo) != nil)

        // The window is a parameter: a longer set may repeat sooner.
        let anHourAgo = Self.song(4, bpm: 120, key: Self.am, lastPlayedAt: Self.now.addingTimeInterval(-3600))
        #expect(AutoMixPicker.score(Self.step(current, anHourAgo, playedWithin: 7200)) == nil)
        #expect(AutoMixPicker.score(Self.step(current, anHourAgo, playedWithin: 1800)) != nil)

        // Never played is fine.
        #expect(AutoMixPicker.score(Self.step(current, Self.song(5, bpm: 120, key: Self.am))) != nil)
    }

    @Test func aGenreChangeCostsMoreWhenTheSetJustChanged() throws {
        let current = Self.song(1, bpm: 120, key: Self.am, genre: "House")
        let other = Self.song(2, bpm: 120, key: Self.am, genre: "Techno")
        let drifting = Self.step(current, other, genreChanges: 0)
        let flipping = Self.step(current, other, genreChanges: 1)
        #expect(!drifting.sameGenre && !drifting.genreChangedRecently)
        #expect(flipping.genreChangedRecently)
        let driftingScore = try #require(AutoMixPicker.score(drifting))
        let flippingScore = try #require(AutoMixPicker.score(flipping))
        #expect(flippingScore > driftingScore)

        // Same genre costs nothing, whatever the set did before.
        let same = Self.step(current, Self.song(3, bpm: 120, key: Self.am, genre: "house"), genreChanges: 2)
        #expect(same.sameGenre && same.genreChangedRecently)
        #expect(try #require(AutoMixPicker.score(same)) < driftingScore)
    }

    @Test func anEnergyJumpIsPenalised() throws {
        let current = Self.song(1, bpm: 120, key: Self.am, loudness: -10)
        let level = Self.step(current, Self.song(2, bpm: 120, key: Self.am, loudness: -10))
        let louder = Self.step(current, Self.song(3, bpm: 120, key: Self.am, loudness: -4))
        #expect(level.energyStep == 0)
        #expect(abs(louder.energyStep - 6) < 1e-9)
        #expect(try #require(AutoMixPicker.score(louder)) > #require(AutoMixPicker.score(level)))

        // Unknown loudness is not a jump.
        #expect(Self.step(current, Self.song(4, bpm: 120, key: Self.am, loudness: nil)).energyStep == 0)
    }

    // MARK: - Picking

    /// One clearly better song, two acceptable ones, one that must never be picked.
    static func pool() -> (current: AutoMixCandidate, best: AutoMixCandidate, okay: AutoMixCandidate,
                           worse: AutoMixCandidate, rejected: AutoMixCandidate) {
        let current = song(1, bpm: 120, key: am, genre: "House", loudness: -10, artist: "Current")
        let best = song(2, bpm: 120, key: am, genre: "House", loudness: -10, artist: "Best")
        let okay = song(3, bpm: 125, key: em, genre: "House", loudness: -11, artist: "Okay")
        let worse = song(4, bpm: 128, key: fMinor, genre: "Techno", loudness: -15, artist: "Worse")
        let rejected = song(5, bpm: 165, key: am, genre: "House", loudness: -10, artist: "Rejected")
        return (current, best, okay, worse, rejected)
    }

    @Test func picksRandomlyAmongAcceptableSongsAndNeverTheRejectedOne() throws {
        let (current, best, okay, worse, rejected) = Self.pool()
        let candidates = [best, okay, worse, rejected]
        var generator = AutoMixSeededGenerator(seed: 42)
        var picks: [Int64] = []
        for _ in 0..<300 {
            let pick = try #require(AutoMixPicker.pick(from: candidates, current: current, recentArtist: "Previous",
                                                       genreChangesInLastSongs: 0, playedWithin: 1800, now: Self.now,
                                                       using: &generator))
            picks.append(pick.id)
        }
        #expect(!picks.contains(rejected.id))
        #expect(Set(picks).isSubset(of: [best.id, okay.id, worse.id]))
        // Random, but leaning: the best song is a real contender and beats the worst one.
        #expect(picks.contains(best.id))
        #expect(picks.contains(okay.id))
        #expect(picks.filter { $0 == best.id }.count > picks.filter { $0 == worse.id }.count)
    }

    @Test func theSameSeedPicksTheSameSongs() {
        let (current, best, okay, worse, _) = Self.pool()
        let candidates = [best, okay, worse]
        var first = AutoMixSeededGenerator(seed: 7)
        var second = AutoMixSeededGenerator(seed: 7)
        let a = (0..<50).map { _ in
            AutoMixPicker.pick(from: candidates, current: current, recentArtist: nil, genreChangesInLastSongs: 0,
                               playedWithin: 1800, now: Self.now, using: &first)?.id
        }
        let b = (0..<50).map { _ in
            AutoMixPicker.pick(from: candidates, current: current, recentArtist: nil, genreChangesInLastSongs: 0,
                               playedWithin: 1800, now: Self.now, using: &second)?.id
        }
        #expect(a == b)
    }

    @Test func picksNothingWhenEveryCandidateIsTooDramatic() {
        let current = Self.song(1, bpm: 120, key: Self.am)
        let candidates = [Self.song(2, bpm: 180, key: Self.am), Self.song(3, bpm: 120, key: Self.am, artist: "Previous")]
        var generator = AutoMixSeededGenerator(seed: 1)
        #expect(AutoMixPicker.pick(from: candidates, current: current, recentArtist: "Previous",
                                   genreChangesInLastSongs: 0, playedWithin: 1800, now: Self.now,
                                   using: &generator) == nil)
        #expect(AutoMixPicker.pick(from: [], current: current, recentArtist: nil, genreChangesInLastSongs: 0,
                                   playedWithin: 1800, now: Self.now, using: &generator) == nil)
    }

    @Test func neverPicksTheSongAlreadyPlayingOrOnePlayedMinutesAgo() throws {
        let current = Self.song(1, bpm: 120, key: Self.am)
        let justPlayed = Self.song(2, bpm: 120, key: Self.am, lastPlayedAt: Self.now.addingTimeInterval(-300))
        let fine = Self.song(3, bpm: 120, key: Self.am, artist: "Fine")
        var generator = AutoMixSeededGenerator(seed: 3)
        for _ in 0..<50 {
            let pick = try #require(AutoMixPicker.pick(from: [current, justPlayed, fine], current: current, recentArtist: nil,
                                                       genreChangesInLastSongs: 0, playedWithin: 1800, now: Self.now,
                                                       using: &generator))
            #expect(pick.id == fine.id)
        }
    }

    // MARK: - Library query

    /// The seeded library with a tempo on every song but one, around a 120 BPM set.
    static func tempoLibrary() throws -> (database: LibraryDatabase, ids: [String: Int64]) {
        let database = try LibraryDatabaseTests.seeded()
        var ids: [String: Int64] = [:]
        try database.writer.read { db in
            for row in try Row.fetchAll(db, sql: "SELECT id, title FROM track") { ids[row["title"]] = row["id"] }
        }
        try database.setBPM(130, trackId: ids["Something"]!)
        try database.setBPM(60, trackId: ids["Yellow Submarine"]!) // half time: the same tempo an octave down
        try database.setBPM(118, trackId: ids["Paranoid Android"]!)
        try database.setBPM(240, trackId: ids["Song A"]!) // double time
        try database.setBPM(300, trackId: ids["Song B"]!) // out of every band
        // "Come Together" keeps no tempo at all.
        return (database, ids)
    }

    @Test func libraryReturnsOnlySongsInTheTempoBand() throws {
        let (database, ids) = try Self.tempoLibrary()
        let candidates = try database.autoMixCandidates(currentBPM: 120, excluding: [], limit: 100)
        #expect(Set(candidates.map(\.id)) == Set([ids["Something"], ids["Yellow Submarine"],
                                                   ids["Paranoid Android"], ids["Song A"]].map { $0! }))
        // Out of band, and no tempo at all, stay out.
        #expect(!candidates.contains { $0.id == ids["Song B"] })
        #expect(!candidates.contains { $0.id == ids["Come Together"] })

        let something = try #require(candidates.first { $0.id == ids["Something"] })
        #expect(something.bpm == 130)
        #expect(something.artist == "The Beatles")
        #expect(something.genre == "Rock")
        #expect(something.year == 1969)
        #expect(something.playCount == 0)
        #expect(something.lastPlayedAt == nil)
    }

    @Test func wholeLibraryExclusionsKeepOrderAndLimit() throws {
        let (database, _) = try Self.tempoLibrary()
        let all = try database.autoMixCandidates(currentBPM: 120, excluding: [], limit: 100)
        let first = try #require(all.first)
        let ids = Array(Int64(10_000)..<Int64(87_000)) + [first.id, first.id]
        let filtered = try database.autoMixCandidates(currentBPM: 120, excluding: ids, limit: 2)
        #expect(filtered.map(\.id) == all.dropFirst().prefix(2).map(\.id))
    }

    @Test func librarySkipsExcludedSongsAndRespectsTheLimit() throws {
        let (database, ids) = try Self.tempoLibrary()
        let all = try database.autoMixCandidates(currentBPM: 120, excluding: [], limit: 100)
        #expect(all.count == 4)

        // Most recently added first.
        let addedAt = try database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, dateAdded FROM track").reduce(into: [Int64: Date]()) { $0[$1["id"]] = $1["dateAdded"] }
        }
        let expectedOrder = all.map(\.id).sorted { first, second in
            let firstDate = addedAt[first]!, secondDate = addedAt[second]!
            return firstDate == secondDate ? first > second : firstDate > secondDate
        }
        #expect(all.map(\.id) == expectedOrder)

        let limited = try database.autoMixCandidates(currentBPM: 120, excluding: [], limit: 2)
        #expect(limited.map(\.id) == Array(expectedOrder.prefix(2)))

        let excluded = try database.autoMixCandidates(currentBPM: 120, excluding: [ids["Song A"]!, ids["Paranoid Android"]!], limit: 100)
        #expect(Set(excluded.map(\.id)) == Set([ids["Something"], ids["Yellow Submarine"]].map { $0! }))

        // Excluding everything in band, and an id that is not there, are both fine.
        #expect(try database.autoMixCandidates(currentBPM: 120, excluding: all.map(\.id) + [9999], limit: 100).isEmpty)
        #expect(try database.autoMixCandidates(currentBPM: 120, excluding: [], limit: 0).isEmpty)
    }

    @Test func libraryFindsTheOctaveOfTheCurrentTempo() throws {
        let (database, ids) = try Self.tempoLibrary()
        // Playing 60 BPM, a 120 BPM song is the same tempo an octave up.
        let half = try database.autoMixCandidates(currentBPM: 60, excluding: [], limit: 100)
        #expect(half.contains { $0.id == ids["Something"] })
        #expect(half.contains { $0.id == ids["Yellow Submarine"] })
        #expect(!half.contains { $0.id == ids["Song A"] })
    }
}
