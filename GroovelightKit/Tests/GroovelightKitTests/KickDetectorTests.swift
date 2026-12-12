import Foundation
import Testing
@testable import BeatKit

/// A 55 Hz kick at the given times over a little noise, at 44.1 kHz.
private func kickTrack(kicks: [TimeInterval], seconds: Double, sampleRate: Double = 44_100) -> [Float] {
    let count = Int(seconds * sampleRate)
    var samples = [Float](repeating: 0, count: count)
    var seed: UInt64 = 42
    for i in 0..<count {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        samples[i] = Float((Double(seed >> 11) / Double(UInt64(1) << 53) - 0.5) * 0.02)
    }
    for start in kicks {
        let from = Int(start * sampleRate)
        let length = Int(0.12 * sampleRate)
        for j in 0..<length where from + j < count {
            let t = Double(j) / sampleRate
            samples[from + j] += Float(0.8 * exp(-t * 30) * sin(2 * .pi * 55 * t))
        }
    }
    return samples
}

struct KickDetectorTests {
    @Test func envelopeRisesWhereTheKickStarts() {
        let rate = 44_100.0
        let samples = kickTrack(kicks: [1.0, 2.0, 3.0], seconds: 4, sampleRate: rate)
        let envelope = KickDetector.onsetEnvelope(samples: samples, sampleRate: rate)
        #expect(envelope.count > 300)
        let median = envelope.sorted()[envelope.count / 2]
        for start in [1.0, 2.0, 3.0] {
            let frame = Int(start * KickDetector.frameRate)
            let peak = envelope[(frame - 5)...(frame + 5)].max() ?? 0
            #expect(peak > median + 0.05, "a kick at \(start) s should stand out")
        }
        // Nothing rises where there is no kick.
        let quiet = envelope[(Int(1.5 * KickDetector.frameRate))...(Int(1.6 * KickDetector.frameRate))].max() ?? 0
        #expect(quiet < 0.2)
    }

    @Test func refinePhaseMovesTheGridOntoTheKicks() {
        let rate = 44_100.0
        // Kicks every half second from 1.0 s; the grid is 40 ms early.
        let samples = kickTrack(kicks: stride(from: 1.0, to: 9.0, by: 0.5).map { $0 }, seconds: 10, sampleRate: rate)
        let wrong = BeatGrid(bpm: 120, firstBeat: 0.96)
        let fixed = KickDetector.refinePhase(samples: samples, sampleRate: rate, grid: wrong)
        #expect(abs(fixed.firstBeat - 1.0) < 0.02, "the grid should sit on the kick, was \(fixed.firstBeat)")
        #expect(fixed.bpm == wrong.bpm)
    }

    @Test func refinePhaseLeavesAGridThatIsAlreadyOnTheKick() {
        let rate = 44_100.0
        let samples = kickTrack(kicks: stride(from: 1.0, to: 9.0, by: 0.5).map { $0 }, seconds: 10, sampleRate: rate)
        let grid = BeatGrid(bpm: 120, firstBeat: 1.0)
        let same = KickDetector.refinePhase(samples: samples, sampleRate: rate, grid: grid)
        #expect(abs(same.firstBeat - grid.firstBeat) < 0.02)
    }

    @Test func firstKickIsWhereTheBeatReallyStarts() {
        let rate = 44_100.0
        // Two seconds of quiet pad, then kicks every half second: the cue is the first kick, not the start of the file.
        var samples = kickTrack(kicks: stride(from: 2.0, to: 9.0, by: 0.5).map { $0 }, seconds: 10, sampleRate: rate)
        for i in 0..<Int(1.9 * rate) { samples[i] = 0.05 * sin(2 * .pi * 400 * Float(i) / Float(rate)) }
        let grid = BeatGrid(bpm: 120, firstBeat: 2.0)
        let cue = KickDetector.firstKick(samples: samples, sampleRate: rate, grid: grid)
        let time = try? #require(cue)
        #expect(time != nil)
        #expect(abs((time ?? 0) - 2.0) < 0.03, "the cue should be the first kick, was \\(time ?? -1)")
    }

    @Test func firstKickWithoutAGridIsTheRawOnset() {
        let rate = 44_100.0
        let samples = kickTrack(kicks: [3.25, 3.75, 4.25], seconds: 6, sampleRate: rate)
        let cue = KickDetector.firstKick(samples: samples, sampleRate: rate)
        #expect(cue != nil)
        #expect(abs((cue ?? 0) - 3.25) < 0.03)
    }

    @Test func beatStrengthsShowWhereTheKickSitsInTheBar() {
        let rate = 44_100.0
        // Kicks on beats 1 and 3 only (a half-time feel), 120 BPM from 0.5 s.
        let kicks = stride(from: 0.5, to: 9.0, by: 1.0).map { $0 }
        let samples = kickTrack(kicks: kicks, seconds: 10, sampleRate: rate)
        let grid = BeatGrid(bpm: 120, firstBeat: 0.5)
        let strengths = KickDetector.beatStrengths(samples: samples, sampleRate: rate, grid: grid)
        #expect(strengths.count >= 16)
        let onKick = strengths[0]
        let offKick = strengths[1]
        #expect(onKick > offKick * 2, "the kick beat should be far stronger than the one without")
        // Every other beat carries the kick.
        #expect(strengths[2] > strengths[3] * 2)
    }
}
