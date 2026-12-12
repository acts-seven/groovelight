import Foundation
import Testing
@testable import BeatKit

/// A track whose sections alternate between two timbres every sectionBars bars, with a kick on every beat.
private func sectionTrack(sectionBars: Int, bars: Int, bpm: Double, sampleRate: Double = 44_100) -> [Float] {
    let secondsPerBar = 240 / bpm
    let count = Int(Double(bars) * secondsPerBar * sampleRate + sampleRate)
    var samples = [Float](repeating: 0, count: count)
    var seed: UInt64 = 7
    for i in 0..<count {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let noise = Float((Double(seed >> 11) / Double(UInt64(1) << 53) - 0.5) * 0.05)
        let t = Double(i) / sampleRate
        let bar = Int(t / secondsPerBar)
        // Section A is bass-heavy, section B is bright: the change at a boundary is unmistakable.
        let tone: Double
        if (bar / sectionBars) % 2 == 0 {
            tone = sin(2 * Double.pi * 90 * t) * 0.4
        } else {
            tone = sin(2 * Double.pi * 3_000 * t) * 0.4
        }
        samples[i] = noise + Float(tone)
    }
    // A kick on every beat, so the grid has something real to sit on.
    let secondsPerBeat = 60 / bpm
    var beat = 0
    while Double(beat) * secondsPerBeat < Double(count) / sampleRate {
        let from = Int(Double(beat) * secondsPerBeat * sampleRate)
        for j in 0..<Int(0.08 * sampleRate) where from + j < count {
            let t = Double(j) / sampleRate
            samples[from + j] += Float(0.7 * exp(-t * 40) * sin(2 * .pi * 55 * t))
        }
        beat += 1
    }
    return samples
}

struct PhraseDetectorTests {
    @Test func findsSixteenBarSections() {
        let grid = BeatGrid(bpm: 120, firstBeat: 0)
        let samples = sectionTrack(sectionBars: 16, bars: 64, bpm: 120)
        #expect(PhraseDetector.phraseBars(samples: samples, sampleRate: 44_100, grid: grid) == 16)
    }

    @Test func findsEightBarSections() {
        let grid = BeatGrid(bpm: 120, firstBeat: 0)
        let samples = sectionTrack(sectionBars: 8, bars: 64, bpm: 120)
        #expect(PhraseDetector.phraseBars(samples: samples, sampleRate: 44_100, grid: grid) == 8)
    }

    @Test func findsThirtyTwoBarSections() {
        let grid = BeatGrid(bpm: 120, firstBeat: 0)
        let samples = sectionTrack(sectionBars: 32, bars: 96, bpm: 120)
        #expect(PhraseDetector.phraseBars(samples: samples, sampleRate: 44_100, grid: grid) == 32)
    }

    @Test func shortAudioIsNotJudged() {
        let grid = BeatGrid(bpm: 120, firstBeat: 0)
        let samples = sectionTrack(sectionBars: 8, bars: 6, bpm: 120)
        #expect(PhraseDetector.phraseBars(samples: samples, sampleRate: 44_100, grid: grid) == nil)
    }
}
