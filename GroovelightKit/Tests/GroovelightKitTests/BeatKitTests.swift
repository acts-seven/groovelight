import Foundation
import GRDB
import LibraryKit
import Testing
@testable import BeatKit

struct FourierTransformTests {
    @Test func pairedButterfliesAgreeWithComplexDFT() {
        for size in [2, 4, 8, 16, 64, 256, 1_024, 2_048] {
            let inputR = (0..<size).map { sin(Double($0) * 0.125) }
            let inputI = (0..<size).map { cos(Double($0) * 0.37) }
            var real = inputR, imag = inputI
            FFT.transform(real: &real, imag: &imag)
            for bin in Set([0, 1, size / 4, size / 2, size - 1]) {
                var r = 0.0, i = 0.0
                for t in 0..<size {
                    let angle = -2 * Double.pi * Double(bin * t) / Double(size)
                    r += inputR[t] * cos(angle) - inputI[t] * sin(angle)
                    i += inputR[t] * sin(angle) + inputI[t] * cos(angle)
                }
                #expect(abs(real[bin] - r) < 1e-8)
                #expect(abs(imag[bin] - i) < 1e-8)
            }
        }
    }
}

struct BeatGridTests {
    @Test func beatsAndPhrases() {
        let grid = BeatGrid(bpm: 120, firstBeat: 0.5) // 0.5 s per beat, 2 s per bar, 16 s per phrase
        #expect(grid.secondsPerBeat == 0.5)
        #expect(grid.beatIndex(at: 0.5) == 0)
        #expect(grid.beatIndex(at: 1.0) == 1)
        #expect(grid.beatIndex(at: 0.49) == -1)
        #expect(grid.beatTime(3) == 2.0)
        #expect(abs(grid.nextBeat(after: 1.2) - 1.5) < 1e-9)
        #expect(abs(grid.nextPhrase(after: 0) - 0.5) < 1e-9)
        #expect(abs(grid.nextPhrase(after: 0.5) - 16.5) < 1e-9)
        #expect(abs(grid.offset(at: 0.55) - 0.05) < 1e-9)
        #expect(grid.isOnBeat(1.01))
    }
}

struct TempoEstimatorTests {
    /// A click track: a short decaying burst on every beat.
    static func clickTrack(bpm: Double, seconds: Double, sampleRate: Double = 44_100, firstBeat: Double = 0.4) -> [Float] {
        var samples = [Float](repeating: 0, count: Int(seconds * sampleRate))
        let period = 60 / bpm * sampleRate
        var time = firstBeat * sampleRate
        while Int(time) + 64 < samples.count {
            for i in 0..<64 {
                let envelope = Float(exp(-Double(i) / 12))
                samples[Int(time) + i] += envelope * Float(sin(Double(i) * 0.7))
            }
            time += period
        }
        return samples
    }

    @Test(arguments: [90.0, 128.0, 174.0])
    func findsTempo(bpm: Double) throws {
        let samples = Self.clickTrack(bpm: bpm, seconds: 30)
        let grid = try #require(TempoEstimator.estimate(samples: samples, sampleRate: 44_100))
        // Tempo is octave-ambiguous by nature: the estimate must be the same tempo up to a power of two.
        let octaves = log2(grid.bpm / bpm)
        #expect(abs(octaves - octaves.rounded()) < 0.05, "detected \(grid.bpm) for \(bpm)")
        #expect(grid.confidence > 0.2)
        // The grid's beats land on the clicks.
        let period = 60 / bpm
        let phase = (grid.firstBeat - 0.4).truncatingRemainder(dividingBy: period)
        #expect(min(abs(phase), period - abs(phase)) < 0.03)
    }

    @Test func silenceHasNoTempo() {
        #expect(TempoEstimator.estimate(samples: [Float](repeating: 0, count: 44_100 * 10), sampleRate: 44_100) == nil)
    }

    @Test func tooShortHasNoTempo() {
        #expect(TempoEstimator.estimate(samples: [1, 0, -1], sampleRate: 44_100) == nil)
    }

    /// A file of barely a second (a short cue region, an intro file) must return a grid or nil,
    /// never crash on a lag the autocorrelation is too short to have.
    @Test(arguments: [1.0, 2.0, 5.0]) func shortAudioIsSafe(seconds: Double) {
        let samples = Self.clickTrack(bpm: 128, seconds: seconds)
        _ = TempoEstimator.estimate(samples: samples, sampleRate: 44_100)
    }
}

struct BassSwapTests {
    @Test func swapMovesBassFromOutgoingToIncoming() {
        let start = BassSwap.cutoffs(progress: 0)
        let middle = BassSwap.cutoffs(progress: 0.5)
        let end = BassSwap.cutoffs(progress: 1)
        #expect(start.outgoingLowPass > 15_000) // full range at the start
        #expect(start.incomingHighPass > 2_000) // no bass on the incoming yet
        #expect(end.outgoingLowPass == 200)     // outgoing left with only bass
        #expect(end.incomingHighPass == 20)     // incoming is now full range
        #expect(middle.outgoingLowPass < start.outgoingLowPass)
        #expect(middle.incomingHighPass < start.incomingHighPass)
        #expect(BassSwap.cutoffs(progress: -1) == start)
        #expect(BassSwap.cutoffs(progress: 2) == end)
    }
}

struct DownbeatDetectorTests {
    /// Beats with a loud accent every fourth beat; the accent stays at firstBeat.
    static func accentedTrack(bpm: Double = 120, seconds: Double = 40, firstBeat: Double = 0.2) -> [Float] {
        var samples = [Float](repeating: 0, count: Int(seconds * 44_100))
        let period = 60 / bpm * 44_100
        var beat = 0
        var time = firstBeat * 44_100
        while Int(time) + 128 < samples.count {
            let amplitude: Float = beat % 4 == 0 ? 1 : 0.2
            for i in 0..<128 {
                samples[Int(time) + i] += amplitude * Float(exp(-Double(i) / 14)) * Float(sin(Double(i) * 0.7))
            }
            time += period
            beat += 1
        }
        return samples
    }

    @Test func findsTheMusicalDownbeat() throws {
        let samples = Self.accentedTrack()
        let grid = try #require(TempoEstimator.estimate(samples: samples, sampleRate: 44_100))
        let result = try #require(DownbeatDetector.adjust(samples: samples, sampleRate: 44_100, grid: grid, seconds: 40))
        let bar = 60 / 120.0 * 4
        let phase = result.grid.firstBeat.truncatingRemainder(dividingBy: bar)
        let error = min(abs(phase - 0.2), bar - abs(phase - 0.2))
        #expect(error < 0.08, "anchor \(phase) should be near the 0.2 s downbeat (confidence \(result.confidence))")
        #expect(result.grid.bpm == grid.bpm)
    }

    @Test func quietTrackKeepsItsGrid() {
        let samples = [Float](repeating: 0.0001, count: 44_100 * 20)
        let grid = BeatGrid(bpm: 120, firstBeat: 0.3)
        let result = DownbeatDetector.adjust(samples: samples, sampleRate: 44_100, grid: grid, seconds: 20)
        #expect(result?.grid == grid)
    }
}

struct MixRecommenderTests {
    @Test func tempoAndKeyRanking() {
        let a = MusicalKey(tonic: 9, isMinor: true) // 8A
        #expect(MixRecommender.score(currentBPM: 128, currentKey: a,
                                     candidateBPM: 70, candidateKey: a) == nil) // outside stretch
        let octave = MixRecommender.score(currentBPM: 128, currentKey: a,
                                          candidateBPM: 64, candidateKey: a)
        let sameKey = MixRecommender.score(currentBPM: 128, currentKey: a,
                                           candidateBPM: 127, candidateKey: a)
        let badKey = MixRecommender.score(currentBPM: 128, currentKey: a,
                                          candidateBPM: 127, candidateKey: MusicalKey(tonic: 6, isMinor: false))
        let unknownKey = MixRecommender.score(currentBPM: 128, currentKey: a,
                                              candidateBPM: 127, candidateKey: nil)
        #expect(octave != nil)
        #expect(sameKey! < unknownKey!)
        // An unknown key is only a small penalty; a known key that clashes is the worst it gets.
        #expect(unknownKey! < badKey!)
        #expect(unknownKey! - sameKey! < 0.1)
        #expect(badKey! - unknownKey! > 0.3)
    }
}

struct KeyDetectorTests {
    /// A sustained chord: a few sine waves at the notes' exact frequencies.
    static func chord(_ notes: [Int], seconds: Double = 8, sampleRate: Double = 44_100) -> [Float] {
        var samples = [Float](repeating: 0, count: Int(seconds * sampleRate))
        for note in notes {
            let frequency = 440 * pow(2, Double(note - 69) / 12)
            for i in samples.indices {
                // A gentle tremolo makes the tone more like an instrument than an endless sine.
                let envelope = 0.7 + 0.3 * sin(Double(i) / sampleRate * 2 * Double.pi * 0.7)
                samples[i] += Float(sin(Double(i) / sampleRate * 2 * Double.pi * frequency) * envelope / Double(notes.count))
            }
        }
        return samples
    }

    @Test func findsMajorAndMinorChords() throws {
        let major = try #require(KeyDetector.detect(samples: Self.chord([69, 73, 76]), sampleRate: 44_100))
        #expect(major.key.tonic == 9, "A major: got \(major.key.display)")
        #expect(major.key.isMinor == false)

        let minor = try #require(KeyDetector.detect(samples: Self.chord([69, 72, 76]), sampleRate: 44_100))
        #expect(minor.key.tonic == 9, "A minor: got \(minor.key.display)")
        #expect(minor.key.isMinor == true)
    }

    @Test func silenceHasNoKey() {
        #expect(KeyDetector.detect(samples: [Float](repeating: 0, count: 44_100 * 8), sampleRate: 44_100) == nil)
    }

    @Test func camelotWheelAndCompatibility() {
        #expect(MusicalKey(tonic: 9, isMinor: true).camelot == "8A")   // A minor
        #expect(MusicalKey(tonic: 0, isMinor: false).camelot == "8B")  // C major
        #expect(MusicalKey(tonic: 11, isMinor: false).camelot == "1B") // B major
        let a = MusicalKey(tonic: 9, isMinor: true) // 8A
        #expect(a.distance(to: a) == 0)
        #expect(a.distance(to: MusicalKey(tonic: 0, isMinor: false)) == 0) // relative major
        #expect(a.distance(to: MusicalKey(tonic: 4, isMinor: true)) == 1)  // E minor: a fifth round the wheel
        #expect(a.distance(to: MusicalKey(tonic: 11, isMinor: true)) == 2) // B minor: a whole tone
        #expect(a.distance(to: MusicalKey(tonic: 0, isMinor: true)) == 2)  // C minor: a minor third
        let tritone = MusicalKey(tonic: 3, isMinor: true) // D♯ minor, opposite 8A on the wheel
        #expect(a.distance(to: tritone) == 3) // the tritone is the worst distance
        #expect(tritone.distance(to: a) == 3) // and the wheel is symmetric
        #expect(a.distance(to: MusicalKey(tonic: 10, isMinor: true)) == 3) // B♭ minor: a minor second, also worst
        #expect(a.distance(to: MusicalKey(tonic: 6, isMinor: false)) == 3) // F♯ major, far away
    }
}

struct MixPlannerTests {
    @Test func octaveResolvesHalfAndDoubleTime() {
        #expect(MixPlanner.octaveAdjusted(70, nearest: 140) == 140)
        #expect(MixPlanner.octaveAdjusted(174, nearest: 87) == 87)
        #expect(MixPlanner.octaveAdjusted(126, nearest: 128) == 126)
    }

    @Test func tempoRatioIsClamped() {
        #expect(abs(MixPlanner.tempoRatio(outgoing: 128, incoming: 126) - 128.0 / 126) < 1e-9)
        #expect(MixPlanner.tempoRatio(outgoing: 128, incoming: 100) == 1 + MixPlanner.maxStretch)
        #expect(MixPlanner.tempoRatio(outgoing: 140, incoming: 70) == 1)
        #expect(MixPlanner.tempoRatio(outgoing: 0, incoming: 120) == 1)
    }

    @Test func planStartsOnPhraseAndAlignsGrids() {
        let outgoing = BeatGrid(bpm: 128, firstBeat: 0.2)
        let incoming = BeatGrid(bpm: 126, firstBeat: 0.1)
        let plan = MixPlanner.plan(outgoing: outgoing, incoming: incoming, at: 10, crossfade: 20)
        #expect(plan.crossfadeStart == outgoing.nextPhrase(after: 10))
        #expect(plan.incomingStart == 0.1)
        #expect(abs(plan.tempoRatio - 128.0 / 126) < 1e-9)
        #expect(plan.phraseBeats == 32)
        #expect(plan.bassSwapProgress == 0.5)
        // At the crossfade start both grids agree on a beat, and the incoming beat period matches the outgoing one.
        #expect(outgoing.isOnBeat(plan.crossfadeStart, tolerance: 0.001))
        #expect(incoming.isOnBeat(plan.incomingStart, tolerance: 0.001))
        let incomingPeriod = incoming.secondsPerBeat / plan.tempoRatio
        #expect(abs(incomingPeriod - outgoing.secondsPerBeat) < 1e-6)
    }

    @Test func finalPhraseFadeStartsOnBoundaryAndLandsIncomingBeat() {
        let outgoing = BeatGrid(bpm: 128, firstBeat: 0.2) // 15 s phrase
        let incoming = BeatGrid(bpm: 126, firstBeat: 0.1)
        let plan = MixPlanner.planFinalPhrase(outgoing: outgoing, incoming: incoming,
                                              at: 170, duration: 200, crossfade: 8)
        // The last boundary before 192 s is 180.2 s, not 192 s (a mid-phrase cut).
        #expect(abs(plan.crossfadeStart - 180.2) < 1e-9)
        #expect(outgoing.isOnBeat(plan.crossfadeStart, tolerance: 1e-6))
        #expect(plan.crossfadeStart >= 170)
        #expect(abs(plan.crossfadeDuration - 8) < 1e-9)
        #expect(plan.incomingStart == 0.1)
        #expect(abs(plan.tempoRatio - 128.0 / 126) < 1e-9)
    }

    @Test func finalPhraseFallsBackWhenBoundaryPassed() {
        let grid = BeatGrid(bpm: 120, firstBeat: 0.5) // 16 s phrase
        let plan = MixPlanner.planFinalPhrase(outgoing: grid, incoming: grid,
                                              at: 100, duration: 104, crossfade: 6)
        #expect(plan.crossfadeStart >= 100)
        #expect(plan.crossfadeDuration <= 6)
        #expect(grid.isOnBeat(plan.crossfadeStart, tolerance: 1e-6) || plan.crossfadeStart == 100)
    }

    @Test func planStartsInTheFuture() {
        let grid = BeatGrid(bpm: 124, firstBeat: 0.3)
        let plan = MixPlanner.plan(outgoing: grid, incoming: grid, at: 42, crossfade: 12)
        #expect(plan.crossfadeStart > 42)
        #expect(plan.crossfadeDuration <= grid.secondsPerPhrase)
    }
}
struct TempoDatabaseTests {
    @Test func setBPMStoresTheCheckedStampAndProgress() throws {
        let database = try LibraryDatabaseTests.seeded()
        let ids = try database.trackLocations().map(\.id)
        let id = ids[0]
        #expect(try database.trackLocations().first { $0.id == id }?.fileSize == 1)

        let before = try database.writer.read { try LibraryDatabase.tempoProgress($0) }
        #expect(before.total == 6) // every seeded track has no BPM
        #expect(before.measured == 0)
        #expect(try database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, limit: 10) }.count == 6)

        try database.setBPM(128, trackId: id)
        let after = try database.writer.read { try LibraryDatabase.tempoProgress($0) }
        #expect(after.total == 6) // all songs started without a BPM
        #expect(after.measured == 1) // one is now checked (a nil result would be checked too)
        #expect(!(try database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, limit: 10) }).contains(id))

        let manual = try database.writer.read({ try Track.fetchOne($0, key: id) })
        #expect(manual?.bpm == 128)
    }

    @Test func unreadableSongsLeaveTheBacklogForAWeek() throws {
        let database = try LibraryDatabaseTests.seeded()
        let id = try database.trackLocations().map(\.id)[0]

        try database.markTempoFailed(trackId: id)
        let backlog = try database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, limit: 10) }
        #expect(!backlog.contains(id))
        #expect(backlog.count == 5)
        #expect(!(try database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, among: [id]) }).contains(id))

        let progress = try database.writer.read { try LibraryDatabase.tempoProgress($0) }
        #expect(progress.failed == 1)
        #expect(progress.measured == 0)
        #expect(progress.total == 6)

        // A week later it is tried again, so a repaired file is not lost for good.
        try database.writer.write { db in
            try db.execute(sql: "UPDATE track SET tempoFailedAt = datetime('now', '-8 days') WHERE id = ?", arguments: [id])
        }
        #expect((try database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, limit: 10) }).contains(id))
        #expect((try database.writer.read { try LibraryDatabase.tempoProgress($0) }).failed == 0)
    }

    @Test func clearingOneSongPutsItBackInTheBacklog() throws {
        let database = try LibraryDatabaseTests.seeded()
        let ids = try database.trackLocations().map(\.id)
        try database.setAnalysis(AudioAnalysis(grid: BeatGrid(bpm: 128, firstBeat: 0.25), key: nil), trackId: ids[0])
        try database.setAnalysis(AudioAnalysis(grid: BeatGrid(bpm: 126, firstBeat: 0.1), key: nil), trackId: ids[1])
        #expect((try database.writer.read { try LibraryDatabase.tempoProgress($0) }).measured == 2)

        try database.clearTempo(trackId: ids[0])
        let backlog = try database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, limit: 10) }
        #expect(backlog.contains(ids[0]))
        #expect(!backlog.contains(ids[1]))
        let row = try database.writer.read({ try Track.fetchOne($0, key: ids[0]) })
        #expect(row?.beatPhase == nil)
        #expect(row?.bpm == 128) // the BPM tag is left alone
        #expect((try database.writer.read { try LibraryDatabase.tempoProgress($0) }).measured == 1)
    }

    @Test func phraseLengthIsStoredAndAskedForOnce() throws {
        let database = try LibraryDatabaseTests.seeded()
        let id = try database.trackLocations().map(\.id)[0]
        try database.setAnalysis(AudioAnalysis(grid: BeatGrid(bpm: 128, firstBeat: 0.25), key: nil), trackId: id)
        #expect(try database.writer.read { try LibraryDatabase.trackIdsNeedingPhrase($0, among: [id]) } == [id])

        try database.setPhraseBars(16, trackId: id)
        #expect(try database.writer.read { try LibraryDatabase.trackIdsNeedingPhrase($0, among: [id]) }.isEmpty)
        let bars = try database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT barsPerPhrase FROM track WHERE id = ?", arguments: [id])
        }
        #expect(bars == 16)

        // A new analysis moves the grid, so the phrase length is measured again.
        try database.setAnalysis(AudioAnalysis(grid: BeatGrid(bpm: 128, firstBeat: 0.3), key: nil), trackId: id)
        #expect(try database.writer.read { try LibraryDatabase.trackIdsNeedingPhrase($0, among: [id]) } == [id])
    }

    @Test func aGridFromAnOlderAnalysisIsMeasuredAgain() throws {
        let database = try LibraryDatabaseTests.seeded()
        let id = try database.trackLocations().map(\.id)[0]
        try database.setAnalysis(AudioAnalysis(grid: BeatGrid(bpm: 128, firstBeat: 0.25), key: nil), trackId: id)
        #expect(!(try database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, limit: 10) }).contains(id))
        #expect((try database.writer.read { try LibraryDatabase.tempoProgress($0) }).measured == 1)

        // An older analysis sits on broadband onsets rather than on the kick: it comes back to the backlog.
        try database.writer.write { db in
            try db.execute(sql: "UPDATE track SET tempoAnalysisVersion = 1 WHERE id = ?", arguments: [id])
        }
        #expect((try database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, limit: 10) }).contains(id))
        #expect((try database.writer.read { try LibraryDatabase.tempoProgress($0) }).measured == 0)
    }

    @Test func aSuccessfulAnalysisClearsTheFailedMark() throws {
        let database = try LibraryDatabaseTests.seeded()
        let id = try database.trackLocations().map(\.id)[1]

        try database.markTempoFailed(trackId: id)
        try database.setAnalysis(AudioAnalysis(grid: nil, key: nil), trackId: id)
        let stillMarked = try database.writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT tempoFailedAt IS NOT NULL FROM track WHERE id = ?", arguments: [id]) ?? true
        }
        #expect(!stillMarked)
        #expect((try database.writer.read { try LibraryDatabase.tempoProgress($0) }).measured == 1)

        // Re-measuring the library puts every song back, the failed ones included.
        try database.setBPM(120, trackId: id)
        try database.clearTempoForReanalysis()
        #expect((try database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, limit: 10) }).count == 6)
    }

    @Test func analysisStoresPhaseAndKeyAndSuggestsMixes() throws {
        let database = try LibraryDatabaseTests.seeded()
        let ids = try database.trackLocations().map(\.id)
        let grid = BeatGrid(bpm: 128, firstBeat: 0.25)
        try database.setAnalysis(AudioAnalysis(grid: grid, key: KeyEstimate(key: MusicalKey(tonic: 9, isMinor: true), confidence: 0.9)),
                                 trackId: ids[0])
        try database.setAnalysis(AudioAnalysis(grid: BeatGrid(bpm: 127, firstBeat: 0.1),
                                               key: KeyEstimate(key: MusicalKey(tonic: 0, isMinor: false), confidence: 0.8)),
                                 trackId: ids[1])
        try database.setAnalysis(AudioAnalysis(grid: BeatGrid(bpm: 127, firstBeat: 0.1),
                                               key: KeyEstimate(key: MusicalKey(tonic: 6, isMinor: false), confidence: 0.8)),
                                 trackId: ids[2])

        let analyzed = try #require(try database.writer.read { try Track.fetchOne($0, key: ids[0]) })
        #expect(analyzed.bpm == 128)
        #expect(analyzed.beatPhase == 0.25)
        #expect(analyzed.beatsPerBar == 4)
        #expect(analyzed.barsPerPhrase == 8)
        #expect(analyzed.keyTonic == 9 && analyzed.keyMinor == true)

        let suggestions = try database.writer.read { try LibraryDatabase.mixSuggestions($0, for: analyzed) }
        #expect(suggestions.first?.id == ids[1]) // C major is the relative of A minor
        #expect(suggestions.contains { $0.id == ids[2] }) // also mixable, just ranked lower
        #expect(!suggestions.contains { $0.id == ids[0] }) // never itself
    }

    @Test func handEditedGridIsStoredWithoutLosingTheKey() throws {
        let database = try LibraryDatabaseTests.seeded()
        let id = try #require(database.trackLocations().first?.id)
        try database.setAnalysis(AudioAnalysis(grid: BeatGrid(bpm: 128, firstBeat: 0.2),
                                               key: KeyEstimate(key: MusicalKey(tonic: 9, isMinor: true), confidence: 0.9)),
                                 trackId: id)
        try database.setGrid(BeatGrid(bpm: 127, firstBeat: 0.35, beatsPerBar: 4, barsPerPhrase: 4), trackId: id)
        let track = try #require(try database.writer.read { try Track.fetchOne($0, key: id) })
        #expect(track.bpm == 127)
        #expect(track.beatPhase == 0.35)
        #expect(track.barsPerPhrase == 4)
        #expect(track.keyTonic == 9 && track.keyMinor == true)
        #expect(!(try database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, limit: 10) }).contains(id))
    }

    @Test func needingTempoAmongFiltersAlreadyChecked() throws {
        let database = try LibraryDatabaseTests.seeded()
        let ids = try database.trackLocations().prefix(3).map(\.id)
        try database.setBPM(nil, trackId: ids[1]) // undecodable: checked, must not be retried
        let needing = try database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, among: Array(ids)) }
        #expect(needing == [ids[0], ids[2]])
    }
}
