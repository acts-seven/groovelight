import Foundation
import Testing
@testable import BeatKit

/// The estimator's octave choice: the old greedy fold could only double or halve, so it could neither leave a
/// triplet subdivision nor keep a slow tempo the 132 BPM prior disagreed with.
struct TempoEstimatorOctaveTests {
    /// Clicks at the given beat offsets (in beats), repeated every `cycle` beats: a short decaying burst each.
    static func track(_ offsets: [Double], amplitudes: [Double]? = nil, cycle: Double = 1, bpm: Double,
                      seconds: Double = 30, sampleRate: Double = 44_100, firstBeat: Double = 0.4) -> [Float] {
        var samples = [Float](repeating: 0, count: Int(seconds * sampleRate))
        let beatSamples = 60 / bpm * sampleRate
        let gains = amplitudes ?? [Double](repeating: 1, count: offsets.count)
        var cycleStart = firstBeat * sampleRate
        while Int(cycleStart) < samples.count {
            for (index, offset) in offsets.enumerated() {
                let start = Int(cycleStart + offset * beatSamples)
                guard start >= 0, start + 64 < samples.count else { continue }
                let gain = Float(gains[index])
                for i in 0..<64 {
                    samples[start + i] += gain * Float(exp(-Double(i) / 12)) * Float(sin(Double(i) * 0.7))
                }
            }
            cycleStart += cycle * beatSamples
        }
        return samples
    }

    /// A slow tempo that is clearly measured must not be pulled up to the 132 BPM prior: the old code folded
    /// 66 into the preferred range and reported 132.
    @Test func aClearlyMeasuredSlowTempoIsNotFoldedUp() throws {
        let grid = try #require(TempoEstimator.estimate(samples: Self.track([0], bpm: 66), sampleRate: 44_100))
        #expect(abs(grid.bpm - 66) < 1, "detected \(grid.bpm)")
        #expect(grid.confidence > 0.2)
    }

    /// A shuffle whose offbeat sits at three quarters of the beat: the old fold doubled 68 to 136, the new
    /// confirmation keeps the beat because the ratio set re-scores 4/3 of the dotted pulse.
    @Test func aSwungGrooveKeepsItsBeat() throws {
        let samples = Self.track([0, 0.75], amplitudes: [1, 0.5], bpm: 68)
        let grid = try #require(TempoEstimator.estimate(samples: samples, sampleRate: 44_100))
        #expect(abs(grid.bpm - 68) < 1, "detected \(grid.bpm)")
    }

    /// The confirmation set is what makes the triplet case reachable: from a peak at three quarters of the beat,
    /// 4/3 lands exactly on it, and the best-scoring ratio wins.
    @Test func confirmationRescoresTheTripletRatios() throws {
        let beatLag = 120.0
        let tripletLag = beatLag * 0.75
        let score: (Int) -> Double = { lag in
            if abs(Double(lag) - beatLag) < 2 { return 1.0 }
            if abs(Double(lag) - tripletLag) < 2 { return 0.6 }
            return 0.1
        }
        let framesPerSecond = 172.0
        let confirmed = try #require(TempoEstimator.confirmedTempo(measuredTempo: 60 * framesPerSecond / tripletLag,
                                                                   bestLag: tripletLag, minBPM: 60, maxBPM: 200,
                                                                   maxLag: 400, score: score))
        #expect(abs(confirmed.tempo - 60 * framesPerSecond / beatLag) < 1e-9)
        #expect(abs(confirmed.lag - beatLag) < 1e-9)
        #expect(confirmed.score == 1.0)
    }

    /// Ratios outside the playable range are never chosen, even when their lag scores well.
    @Test func confirmationKeepsWithinTheTempoLimits() throws {
        let score: (Int) -> Double = { lag in
            if lag == 36 { return 3.0 } // 190 * 1.5 = 285 BPM: out of range, must be skipped
            if lag == 54 { return 2.0 } // 190 BPM itself
            return 1.0
        }
        let confirmed = try #require(TempoEstimator.confirmedTempo(measuredTempo: 190, bestLag: 54, minBPM: 60,
                                                                   maxBPM: 200, maxLag: 400, score: score))
        #expect(confirmed.tempo == 190)
    }

    /// A plain four-on-the-floor click must still be found at its own tempo.
    @Test func aStraightClickTrackKeepsItsTempo() throws {
        let grid = try #require(TempoEstimator.estimate(samples: Self.track([0], bpm: 120), sampleRate: 44_100))
        #expect(abs(grid.bpm - 120) < 1, "detected \(grid.bpm)")
    }
}
