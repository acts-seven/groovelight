import Foundation

/// One song the auto-DJ may play next: only what the picker needs to judge a step.
/// Declared here, beside the picker; `LibraryKit` re-exports it under the same name.
public struct AutoMixCandidate: Sendable, Equatable {
    public var id: Int64
    /// Tempo in beats per minute. 0 when it was never measured: such a song is never mixed.
    public var bpm: Double
    public var key: MusicalKey?
    public var genre: String?
    public var year: Int?
    /// Integrated loudness in LUFS, nil when unknown.
    public var loudness: Double?
    public var artist: String
    public var playCount: Int
    public var lastPlayedAt: Date?

    public init(id: Int64, bpm: Double, key: MusicalKey? = nil, genre: String? = nil, year: Int? = nil,
                loudness: Double? = nil, artist: String = "", playCount: Int = 0, lastPlayedAt: Date? = nil) {
        self.id = id
        self.bpm = bpm
        self.key = key
        self.genre = genre
        self.year = year
        self.loudness = loudness
        self.artist = artist
        self.playCount = playCount
        self.lastPlayedAt = lastPlayedAt
    }
}

/// The auto-DJ's choice of what plays next: at random, but only among songs that are a small step away from the one
/// playing, so a set drifts gradually instead of jumping. Nothing here plays or queues anything; the caller does that
/// with the song this returns.
public enum AutoMixPicker {
    /// How far a candidate is from the song playing.
    public struct Step: Sendable, Equatable {
        /// The candidate's tempo against the current one after octave folding (1 = the same tempo).
        /// 0 when either song has no usable tempo, which `score` rejects.
        public var tempoRatio: Double
        /// Steps round the Camelot wheel, 0 when either key is unknown.
        public var keySteps: Int
        /// Whether both songs are in the same genre (two unknown genres count as the same: no evidence of a change).
        public var sameGenre: Bool
        /// Whether the set already changed genre in the last few songs, which makes another change a flip.
        public var genreChangedRecently: Bool
        /// The candidate's loudness minus the current one, in LU. 0 when either is unknown.
        public var energyStep: Double
        /// Whether the candidate was played within the window passed to `step` (never picked).
        public var recentlyPlayed: Bool
        /// Whether the candidate is by the artist of the previous song (never picked).
        public var sameArtist: Bool
        /// Seconds since the candidate last played, nil when it never did. Only costs a soft penalty.
        public var playedAgo: TimeInterval?

        public init(tempoRatio: Double, keySteps: Int, sameGenre: Bool, genreChangedRecently: Bool,
                    energyStep: Double, recentlyPlayed: Bool, sameArtist: Bool, playedAgo: TimeInterval? = nil) {
            self.tempoRatio = tempoRatio
            self.keySteps = keySteps
            self.sameGenre = sameGenre
            self.genreChangedRecently = genreChangedRecently
            self.energyStep = energyStep
            self.recentlyPlayed = recentlyPlayed
            self.sameArtist = sameArtist
            self.playedAgo = playedAgo
        }
    }

    /// A song played this recently is never picked again (30 minutes).
    public static let defaultPlayedWithin: TimeInterval = 30 * 60
    /// A key this many steps round the Camelot wheel is never picked.
    public static let maxKeySteps = 4

    // Weights, lower is better. Tempo dominates: a mix that cannot be beat-matched is not a mix at all.
    public static let tempoWeight = 1.0
    public static let keyStepWeight = 0.3
    public static let genreChangeWeight = 0.35
    /// A genre change costs this much more when the set has just changed genre, so it drifts rather than flips.
    public static let genreFlipMultiplier = 2.0
    /// Per LU of loudness difference: a 5 LU jump costs 0.4, about as much as a genre change.
    public static let energyWeight = 0.08
    /// Most a song played in the last day costs, fading linearly to nothing at `recentPlayWindow`.
    public static let recentPlayWeight = 0.3
    public static let recentPlayWindow: TimeInterval = 24 * 60 * 60

    /// Measures the step from the song playing to a candidate.
    /// - Parameters:
    ///   - recentArtist: the artist of the song before the current one, which the candidate may not repeat.
    ///   - genreChangesInLastSongs: how many times the set changed genre in the last few songs.
    ///   - playedWithin: how recently a song must have played to be ruled out.
    public static func step(from current: AutoMixCandidate, to candidate: AutoMixCandidate, recentArtist: String?,
                            genreChangesInLastSongs: Int, now: Date = .now,
                            playedWithin: TimeInterval = defaultPlayedWithin) -> Step {
        let ratio: Double
        if current.bpm > 0, candidate.bpm > 0 {
            ratio = MixPlanner.octaveAdjusted(candidate.bpm, nearest: current.bpm) / current.bpm
        } else {
            ratio = 0
        }
        let keySteps = current.key.map { from in candidate.key.map { from.distance(to: $0) } ?? 0 } ?? 0
        let playedAgo = candidate.lastPlayedAt.map { max(0, now.timeIntervalSince($0)) }
        var energyStep = 0.0
        if let candidateLoudness = candidate.loudness, let currentLoudness = current.loudness {
            energyStep = candidateLoudness - currentLoudness
        }
        return Step(tempoRatio: ratio,
                    keySteps: keySteps,
                    sameGenre: normalized(current.genre) == normalized(candidate.genre),
                    genreChangedRecently: genreChangesInLastSongs > 0,
                    energyStep: energyStep,
                    recentlyPlayed: playedAgo.map { $0 <= playedWithin } ?? false,
                    sameArtist: artistKey(recentArtist) != nil && artistKey(recentArtist) == artistKey(candidate.artist),
                    playedAgo: playedAgo)
    }

    /// How good a step is: lower is better, nil means too dramatic to ever pick (tempo beyond the stretch limit,
    /// a key 4 or more steps away, the previous song's artist, or a song played within the window).
    public static func score(_ step: Step) -> Double? {
        guard step.tempoRatio > 0 else { return nil }
        let limit = log(1 + MixPlanner.maxStretch)
        let tempoError = abs(log(step.tempoRatio))
        guard tempoError <= limit else { return nil }
        guard step.keySteps < maxKeySteps else { return nil }
        guard !step.sameArtist, !step.recentlyPlayed else { return nil }

        var score = tempoError / limit * tempoWeight
        score += Double(max(0, step.keySteps)) * keyStepWeight
        if !step.sameGenre {
            score += genreChangeWeight * (step.genreChangedRecently ? genreFlipMultiplier : 1)
        }
        score += abs(step.energyStep) * energyWeight
        if let playedAgo = step.playedAgo, playedAgo < recentPlayWindow {
            score += recentPlayWeight * (1 - playedAgo / recentPlayWindow)
        }
        return score
    }

    /// Picks the next song: the candidates too dramatic to mix are dropped, and one of the rest is drawn at random
    /// with a weight of 1 / (1 + score), so it is random but leans toward the smaller steps.
    /// The song playing is never picked, and nil means nothing in `candidates` can follow.
    public static func pick(from candidates: [AutoMixCandidate], current: AutoMixCandidate, recentArtist: String?,
                            genreChangesInLastSongs: Int, playedWithin: TimeInterval = defaultPlayedWithin,
                            now: Date = .now, using generator: inout some RandomNumberGenerator) -> AutoMixCandidate? {
        var weighted: [(candidate: AutoMixCandidate, weight: Double)] = []
        for candidate in candidates where candidate.id != current.id {
            let step = step(from: current, to: candidate, recentArtist: recentArtist,
                            genreChangesInLastSongs: genreChangesInLastSongs, now: now, playedWithin: playedWithin)
            guard let score = score(step) else { continue }
            weighted.append((candidate, 1 / (1 + score)))
        }
        guard !weighted.isEmpty else { return nil }
        let total = weighted.reduce(0) { $0 + $1.weight }
        var draw = Double.random(in: 0..<total, using: &generator)
        for entry in weighted {
            draw -= entry.weight
            if draw < 0 { return entry.candidate }
        }
        return weighted.last?.candidate // only reached if rounding leaves the draw on the very edge
    }

    /// `pick` with the system generator, for callers that do not need a repeatable choice.
    public static func pick(from candidates: [AutoMixCandidate], current: AutoMixCandidate, recentArtist: String?,
                            genreChangesInLastSongs: Int, playedWithin: TimeInterval = defaultPlayedWithin,
                            now: Date = .now) -> AutoMixCandidate? {
        var generator = SystemRandomNumberGenerator()
        return pick(from: candidates, current: current, recentArtist: recentArtist,
                    genreChangesInLastSongs: genreChangesInLastSongs, playedWithin: playedWithin, now: now,
                    using: &generator)
    }

    /// Case, diacritic and width insensitive name, nil when there is nothing to compare.
    static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// An artist name without a leading "The", so "The Beatles" and "Beatles" are one artist.
    static func artistKey(_ value: String?) -> String? {
        guard var key = normalized(value) else { return nil }
        if key.hasPrefix("the ") { key.removeFirst(4) }
        return key
    }
}
