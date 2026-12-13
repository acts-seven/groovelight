import BeatKit
import Foundation
import GRDB
import LibraryKit
import Testing

struct OpeningVerificationTests {
    let grid = BeatGrid(bpm: 127.35, firstBeat: 0.23)
    func check(_ times: [Double], duration: Double = 200, sampleRate: Double = 48_000,
               grid customGrid: BeatGrid? = nil, cue: Double? = nil) -> OpeningVerification {
        let g = customGrid ?? grid
        let track = TimingTrend.throughLast(grid: g, firstKick: times.first, lastKick: times.last,
                                            onsets: times, sampleRate: sampleRate)
        return OpeningVerification.measure(grid: g, cue: cue ?? g.firstBeat, duration: duration,
                                          onsets: times, trackTrend: track, sampleRate: sampleRate)
    }
    func pulse(_ count: Int, drift: Double = 0, rate: Double = 48_000) -> [Double] {
        (0..<count).map { beat in
            ((grid.beatTime(beat) + drift * Double(beat) / Double(count-1)) * rate).rounded() / rate
        }
    }

    @Test func exactRepeatedBeatsAndSubdivisions() {
        let times = pulse(256)
        let mixed = (times + times.dropLast().map { $0 + 0.5 * grid.secondsPerBeat }).sorted()
        let result = check(mixed)
        #expect(result.isVerified)
        #expect(result.beatCount == 64 && result.matchedBeats == 64)
        #expect(result.quarterSupport == [16,16,16,16])
        #expect(abs(result.trackTrend?.projectedDrift ?? 1) < 0.0001)
    }

    @Test func inaccuratePhaseTempoOrMissingTailReject() {
        let times = pulse(256)
        #expect(!check(times, cue: grid.firstBeat+0.08).isVerified)
        #expect(!check(times, grid: BeatGrid(bpm: 127.1, firstBeat: grid.firstBeat)).isVerified)
        #expect(!check(Array(times.prefix(60)), duration: times[60]).isVerified)
        let sparse = times.enumerated().compactMap { index, time in index % 2 == 0 ? time : nil }
        #expect(!check(sparse).isVerified)
        let noFirstQuarter = Array(times.dropFirst(16))
        #expect(!check(noFirstQuarter).isVerified)
    }

    @Test func pickupHasSeparateBarAndPhraseEntries() {
        let g = BeatGrid(bpm: 120, firstBeat: 0.25, barsPerPhrase: 8, phraseStartBar: 1)
        let kick = 5.1
        let bar = OpeningVerification.cue(grid: g, firstKick: kick, phrase: false)
        let phrase = OpeningVerification.cue(grid: g, firstKick: kick, phrase: true)
        #expect(bar == 6.25 && phrase == 18.25)
        #expect(OpeningVerification.cue(grid: g, firstKick: 6.26, phrase: false) == 6.26)
        let times = (12..<172).map { g.beatTime($0) }
        #expect(check(times, grid: g, cue: bar).isVerified)
        #expect(check(times, grid: g, cue: phrase).isVerified)
    }

    @Test func lateTempoChangeAndReturningDriftFailTheOpening() {
        let times = pulse(256)
        let excursion = times.enumerated().map { i, t in t + ((16..<48).contains(i) ? 0.010 : 0) }
        #expect(!check(excursion).isVerified)
        let changed = times.enumerated().map { i, t in t + (i >= 192 ? 0.006 : 0) }
        let result = check(changed)
        #expect(result.openingTrend?.verified == true)
        #expect(result.trackTrend?.verified == false && !result.isVerified)
    }

    @Test func millisecondBoundIncludesNativeResolutionAndEndpointUncertainty() {
        for rate in [44_100.0,48_000,96_000] {
            let allowed = check(pulse(256, drift: 0.00075, rate: rate), sampleRate: rate)
            let drifted = check(pulse(256, drift: 0.00115, rate: rate), sampleRate: rate)
            #expect(allowed.isVerified)
            #expect(!drifted.isVerified && drifted.trackTrend?.verified == false)
            #expect((allowed.trackTrend?.uncertainty ?? 1) >= 2/rate)
        }
    }

    @Test func actualEndpointsMustBeObservedAndAgreeWithSourceKicks() throws {
        let times = pulse(256)
        for endpoint in [0, 63] {
            var outlier = times
            outlier[endpoint] += 0.012
            #expect(!check(outlier).isVerified)
            var missing = times
            missing.remove(at: endpoint)
            #expect(!check(missing).isVerified)
        }
        for endpoint in [0, 255] {
            var missing = times
            missing.remove(at: endpoint)
            let trend = try #require(TimingTrend.throughLast(grid: grid, firstKick: times.first, lastKick: times.last,
                                                             onsets: missing, sampleRate: 48_000))
            #expect(!trend.verified)
        }
        let held = try #require(TimingTrend.throughLast(grid: grid, firstKick: times.first, lastKick: times.last,
                                                        onsets: times, sampleRate: 48_000))
        var separateKicks = times
        separateKicks[0] += 0.012
        let discardedOutlier = OpeningVerification.measure(grid: grid, cue: grid.firstBeat, duration: 200,
            onsets: times, trackTrend: held, sampleRate: 48_000, observedKicks: separateKicks)
        #expect(!discardedOutlier.isVerified)
        let syncopatedTail = try #require(TimingTrend.throughLast(grid: grid, firstKick: times.first,
            lastKick: times.last! + 0.5*grid.secondsPerBeat, onsets: times, sampleRate: 48_000))
        #expect(!syncopatedTail.verified)
    }

    @Test func storedOffsetsRecheckAnArbitraryOutgoingWindow() throws {
        let times = pulse(256)
        var source = times
        source[151] += 0.006
        let stored = try #require(TrackBeatEvidence(grid: grid, onsets: times, observedKicks: source, sampleRate: 48_000))
        #expect(stored.trend(first: 16, last: 47, period: grid.secondsPerBeat, beatsPerBar: 4)?.verified == true)
        #expect(stored.trend(first: 16, last: 79, period: grid.secondsPerBeat, beatsPerBar: 4)?.verified == true)
        #expect(stored.trend(first: 88, last: 151, period: grid.secondsPerBeat, beatsPerBar: 4)?.verified == false)
        #expect(stored.trend(first: -1, last: 62, period: grid.secondsPerBeat, beatsPerBar: 4) == nil)
    }

    @Test func extractedAttacksResolveSubMillisecondInitialOffsets() throws {
        for rate in [44_100,48_000,96_000] {
            func transient(_ at: Double) throws -> Double {
                var pcm = [Float](repeating: 0, count: rate)
                let sample = Int((at*Double(rate)).rounded())
                for i in 0..<(rate/6) {
                    let time = Double(i)/Double(rate)
                    pcm[sample+i] = Float((0.4*cos(2 * .pi * 2_500*time)*exp(-500*time)
                                          + 0.7*sin(2 * .pi * 65*time)*exp(-30*time)))
                }
                return try #require(OpeningOnsets.extract(pcm, sampleRate: Double(rate)).first)
            }
            let first = try transient(0.2511)
            let second = try transient(0.2518)
            #expect(abs(first-0.2511) < 0.0005)
            #expect(abs((second-first) - 0.0007) < 0.00015)
        }
    }

    @Test func repeatedWaveformRecoversTimingAcrossVariableCandidateFeet() throws {
        let rate = 12_000
        let grid = BeatGrid(bpm: 120, firstBeat: 0.12)
        let trueTimes = (0..<72).map { grid.beatTime($0) }
        var pcm = [Float](repeating: 0, count: rate*37)
        for onset in trueTimes {
            let start = Int((onset*Double(rate)).rounded())
            for i in 0..<1_500 {
                let t = Double(i)/Double(rate)
                let click = cos(2 * .pi * (1000*t - 12_000*t*t)) * exp(-150*t)
                pcm[start+i] = Float(0.35*click + 0.6*sin(2 * .pi * 61*t)*exp(-28*t))
            }
        }
        let approximate = trueTimes.enumerated().map { i,t in t + Double((i*7)%13-6)*0.00065 }
        let landmarks = RepeatedKick.capture(samples: pcm, sampleRate: Double(rate), times: approximate, offset: 0, from: 0)
        let evidence = try #require(RepeatedKick.evidence(grid: grid, landmarks: landmarks, firstKick: trueTimes[0],
                                                          lastKick: trueTimes.last!, allowRefinement: false))
        #expect(evidence.times.count >= 60)
        let offsets = evidence.times.map { grid.offset(at: $0) }
        #expect((offsets.max() ?? 1) - (offsets.min() ?? 0) < 0.0005)
        #expect(evidence.grid == grid)
    }

    @Test func recurringKickOnBeatTwoRefinesTempoWithoutUsingTheOpeningOrOutro() throws {
        let source = BeatGrid(bpm: 132.981, firstBeat: 0.12)
        var estimate = source
        estimate.bpm -= 0.004
        let rate = 12_000.0
        var pcm = [Float](repeating: 0, count: 1_200)
        for j in 0..<600 {
            let t = Double(j)/rate
            pcm[360+j] = Float(0.35*cos(2 * .pi * (1000*t - 12_000*t*t))*exp(-150*t)
                               + 0.6*sin(2 * .pi * 61*t)*exp(-28*t))
        }
        let beats = Array(stride(from: 1, through: 797, by: 4))
        func fit(_ grid: BeatGrid, lateShift: Double, pickup: Double = 0, smear: Bool = false) throws -> RepeatedKick.Evidence {
            let landmarks = beats.flatMap { beat in
                let spread = smear ? Double((beat / 4) % 11 - 5) * 0.00045 : 0
                let time = source.beatTime(beat) + (beat > 733 ? lateShift : 0) + spread
                return RepeatedKick.capture(samples: pcm, sampleRate: rate, times: [0.03], offset: time-0.03, from: 0)
            }
            return try #require(RepeatedKick.evidence(grid: grid, landmarks: landmarks,
                firstKick: source.beatTime(1)-pickup, lastKick: source.beatTime(797)+lateShift+pickup,
                allowRefinement: true))
        }
        let refined = try fit(estimate, lateShift: 0)
        #expect(abs(refined.grid.beatTime(797)-source.beatTime(797)) < 0.0001)
        #expect(refined.times.count < beats.count)
        #expect(abs(try #require(refined.times.first)-source.beatTime(1)) < 0.0001)
        #expect(abs(try #require(refined.times.last)-source.beatTime(797)) < 0.0001)
        // A tempo correction supported only by the interior would worsen this outro.
        let shift = estimate.beatTime(797)-source.beatTime(797)
        #expect(try fit(estimate, lateShift: shift).grid == estimate)
        #expect(try fit(estimate, lateShift: 0, pickup: 0.2).grid == estimate)
        #expect(try fit(estimate, lateShift: 0, smear: true).grid == estimate)
        estimate.isLocked = true
        #expect(try fit(estimate, lateShift: 0).grid == estimate)
    }

    @Test func manualRetimeClearsAndCannotReattachStaleEvidence() throws {
        let db = try LibraryDatabaseTests.seeded()
        let id = try #require(db.trackLocations().first?.id)
        try db.setGrid(grid, trackId: id)
        let result = check(pulse(256))
        #expect(try db.setOpeningVerifications([result], forLockedGrid: grid, trackId: id))
        let stored = try db.writer.read { try Track.fetchOne($0, key: id)?.openingVerifications }
        #expect(stored?.first == result)
        var revised = grid
        revised.firstBeat += 0.06
        try db.setGrid(revised, trackId: id)
        #expect(try !db.setOpeningVerifications([result], forLockedGrid: grid, trackId: id))
        #expect(try db.writer.read { try Track.fetchOne($0, key: id)?.openingVerifications } == nil)
    }
}
