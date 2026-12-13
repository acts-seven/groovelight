import BeatKit
import Foundation
import GRDB
import LibraryKit
import Testing

struct TrackPulseTests {
    private func section(_ start: Double, _ bpm: Double, duration: Double = 20, estimate: Double? = nil) -> PulseWindow {
        let hits = Array(stride(from: start + 0.07, to: start + duration, by: 60 / bpm))
        return PulseWindow(start: start, duration: duration, observedBPM: estimate ?? bpm, kickTimes: hits)
    }

    @Test func consistentSectionsSurviveASilentBreakAndTail() {
        let silence = PulseWindow(start: 20, duration: 20, observedBPM: nil, kickTimes: [])
        let tail = PulseWindow(start: 60, duration: 20, observedBPM: nil, kickTimes: [])
        let (grid, stability, _) = TrackPulse.fit([section(0, 120), silence, section(40, 120), tail])
        #expect(stability == .stable)
        #expect(abs((grid?.bpm ?? 0) - 120) < 0.06)
    }

    @Test func conflictingOutroIsNotAStableGrid() {
        let (_, stability, _) = TrackPulse.fit([section(0, 120), section(20, 120), section(40, 120), section(60, 137)])
        #expect(stability == .drifting)
    }

    @Test func alternatingOctaveGuessesUseAllKickTimes() {
        let (grid, stability, _) = TrackPulse.fit([section(0, 128, duration: 30),
                                                   section(30, 128, duration: 30, estimate: 64),
                                                   section(60, 128, duration: 30)])
        #expect(abs((grid?.bpm ?? 0) - 128) < 0.06)
        #expect(stability == .stable)
    }

    @Test func fullPulseSurvivesUnanimousHalfTimeLocalEstimates() {
        let windows = [0.0, 30, 60].map { section($0, 128, duration: 30, estimate: 64) }
        let (grid, stability, _) = TrackPulse.fit(windows)
        #expect(abs((grid?.bpm ?? 0) - 128) < 0.06)
        #expect(stability == .stable)
    }

    @Test func integerTempoPriorUsesSourceAttacksAndChecksAccumulatedDrift() {
        func compare(_ fit: Double, source: Double, count: Int = 1024, locked: Bool = false,
                     stability: GridStability = .stable) -> WholeNumberTempo {
            let grid = BeatGrid(bpm: fit, firstBeat: 0.11, isLocked: locked)
            let onsets = (0..<count).map { (0.11 + Double($0)*60/source)*48_000 }.map { $0.rounded()/48_000 }
            return WholeNumberTempo.compare(grid: grid, stability: stability, firstKick: onsets.first,
                                            lastKick: onsets.last, onsets: onsets, sampleRate: 48_000)
        }
        #expect(compare(124, source: 124).decision == .alreadyWhole)
        #expect(compare(123.99995, source: 124).decision == .selectedWhole)
        #expect(compare(127.04, source: 127.04).decision == .accumulatedDifference)
        #expect(compare(127.0004, source: 127.0004).decision == .accumulatedDifference)
        #expect(compare(127.00008, source: 127.00008).decision == .fractionalFitsBetter)
        #expect(compare(123.99995, source: 124, count: 32).decision == .insufficientEvidence)
        #expect(compare(123.99995, source: 124, locked: true).decision == .locked)
        #expect(compare(123.99995, source: 124, stability: .drifting).decision == .unstable)
        let half = compare(63.499, source: 127)
        #expect(half.decision != .selectedWhole && half.wholeBPM == 63)
    }

    @Test func kickEnvelopeKeepsFileClockAtCommonSampleRates() {
        for rate in [44_100, 48_000, 88_200] {
            var pcm = [Float](repeating: 0, count: rate * 31)
            for i in 0..<(rate / 8) {
                let t = Double(i) / Double(rate)
                pcm[30 * rate + i] = Float(sin(2 * .pi * 65 * t) * exp(-35 * t))
            }
            let envelope = KickDetector.onsetEnvelope(samples: pcm, sampleRate: Double(rate))
            #expect(abs((KickDetector.attacks(in: envelope).first ?? 0) - 30) < 0.016)
        }
    }

    @Test func broadbandPickupPrecedesItsBassBodyAndSurvivesOffbeatPlacement() throws {
        let rate = 24_000
        var pcm = [Float](repeating: 0, count: rate * 3)
        for i in pcm.indices {
            let t = Double(i) / Double(rate)
            var sample = 0.025 * sin(2 * .pi * 52 * t) * min(1, t / 0.4)
            for onset in [0.31, 0.73] where t >= onset && t < onset + 0.018 {
                sample += 0.3 * cos(2 * .pi * 4_700 * (t - onset)) * exp(-170 * (t - onset))
            }
            for onset in [1.125, 1.625, 2.125] {
                let elapsed = t - onset
                if elapsed >= 0, elapsed < 0.008 {
                    sample += 0.7 * cos(2 * .pi * 3_300 * elapsed) * exp(-350 * elapsed)
                }
                if elapsed >= 0.018, elapsed < 0.17 {
                    sample += 0.8 * sin(2 * .pi * 61 * (elapsed - 0.018)) * exp(-27 * (elapsed - 0.018))
                }
            }
            pcm[i] = Float(sample)
        }
        let envelope = KickDetector.onsetEnvelope(samples: pcm, sampleRate: Double(rate))
        let first = try #require(KickDetector.cueEdges(KickDetector.attackEdges(samples: pcm, sampleRate: Double(rate),
                                                                               envelope: envelope)).first)
        #expect(abs(first - 1.125) <= 0.012)
        let offbeatGrid = BeatGrid(bpm: 120, firstBeat: 0.38)
        #expect(KickDetector.firstKick(samples: pcm, sampleRate: Double(rate), grid: offbeatGrid) == first)
    }

    @Test func sampleZeroKickAndSubthresholdSilence() throws {
        let rate = 22_050
        var pcm = (0..<rate).map { i in
            let t = Double(i) / Double(rate)
            return Float(0.8 * cos(2 * .pi * 70 * t) * exp(-35 * t))
        }
        func edges() -> [Double] {
            let envelope = KickDetector.onsetEnvelope(samples: pcm, sampleRate: Double(rate))
            return KickDetector.cueEdges(KickDetector.attackEdges(samples: pcm, sampleRate: Double(rate), envelope: envelope))
        }
        #expect(try #require(edges().first) <= 0.004)
        pcm = pcm.map { $0 * 0.0006 }
        #expect(edges().isEmpty)
    }

    @Test func previousVersionAndLockedCorrectionsSurviveAnalysis() throws {
        let db = try LibraryDatabaseTests.seeded()
        let id = try #require(db.trackLocations().first?.id)
        let grid = BeatGrid(bpm: 125.5, firstBeat: 0.05)
        try db.setAnalysis(AudioAnalysis(grid: grid, key: nil, firstKick: 1.0), trackId: id)
        try db.writer.write { db in try db.execute(sql: "UPDATE track SET tempoAnalysisVersion = 2 WHERE id = ?", arguments: [id]) }
        #expect(try !db.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, limit: 10) }.contains(id))
        try db.clearTempo(trackId: id)
        #expect(try db.writer.read { try Track.fetchOne($0, key: id)?.firstKickAt } == nil)
        try db.setGrid(grid, trackId: id)
        try db.clearTempoForReanalysis()
        try db.setAnalysis(AudioAnalysis(grid: nil, key: nil), trackId: id)
        let locked = try db.writer.read { try Track.fetchOne($0, key: id) }
        #expect(locked?.gridLocked == true && locked?.bpmExact == 125.5)
    }
}
