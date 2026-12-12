import Foundation
import Testing
@testable import BeatKit

/// A track whose sections alternate between two timbres every sectionBars bars, with a kick on every beat.
private func sectionTrack(sectionBars: Int, bars: Int, bpm: Double, offsetBars: Int = 0,
                          sampleRate: Double = 44_100) -> [Float] {
    let secondsPerBar = 240 / bpm
    let count = Int(Double(bars) * secondsPerBar * sampleRate + sampleRate)
    var samples = [Float](repeating: 0, count: count)
    var seed: UInt64 = 7
    for i in 0..<count {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let noise = Float((Double(seed >> 11) / Double(UInt64(1) << 53) - 0.5) * 0.05)
        let t = Double(i) / sampleRate
        let bar = Int(t / secondsPerBar)
        // offsetBars is a percussion intro: the first section starts that many bars in.
        let section = max(0, bar - offsetBars) / sectionBars
        // Section A is bass-heavy, section B is bright: the change at a boundary is unmistakable.
        let tone: Double
        if section % 2 == 0 {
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

/// A steady pad whose kick pattern alternates every sectionBars bars: four on the floor, then half-time.
/// The timbre never changes, so only the drum pattern marks the sections.
private func kickPatternTrack(sectionBars: Int, bars: Int, bpm: Double, sampleRate: Double = 44_100) -> [Float] {
    let secondsPerBar = 240 / bpm
    let secondsPerBeat = 60 / bpm
    let count = Int(Double(bars) * secondsPerBar * sampleRate + sampleRate)
    var samples = [Float](repeating: 0, count: count)
    for i in 0..<count {
        let t = Double(i) / sampleRate
        samples[i] = Float(0.05 * sin(2 * .pi * 220 * t))
    }
    var beat = 0
    while Double(beat) * secondsPerBeat < Double(count) / sampleRate {
        let bar = Int(Double(beat) * secondsPerBeat / secondsPerBar)
        // Four kicks a bar in section A, two in section B.
        if (bar / sectionBars) % 2 == 0 || beat % 4 == 0 || beat % 4 == 2 {
            let from = Int(Double(beat) * secondsPerBeat * sampleRate)
            for j in 0..<Int(0.08 * sampleRate) where from + j < count {
                let t = Double(j) / sampleRate
                samples[from + j] += Float(0.7 * exp(-t * 40) * sin(2 * .pi * 55 * t))
            }
        }
        beat += 1
    }
    return samples
}

struct PhraseDetectorTests {
    @Test func triesShortSections() {
        #expect(PhraseDetector.candidates == [2, 4, 8, 16, 32, 64])
    }

    @Test func findsTwoBarSections() {
        let grid = BeatGrid(bpm: 120, firstBeat: 0)
        let samples = sectionTrack(sectionBars: 2, bars: 64, bpm: 120)
        #expect(PhraseDetector.phraseBars(samples: samples, sampleRate: 44_100, grid: grid) == 2)
    }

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

    @Test func reportsConfidenceAndPhraseStarts() throws {
        let grid = BeatGrid(bpm: 120, firstBeat: 0)
        let samples = sectionTrack(sectionBars: 8, bars: 64, bpm: 120)
        let found = try #require(PhraseDetector.detectPhrases(samples: samples, sampleRate: 44_100, grid: grid))
        #expect(found.bars == 8)
        #expect(found.confidence > 0 && found.confidence <= 1)
        #expect(Array(found.phraseStarts.prefix(4)) == [0, 8, 16, 24])
        #expect(found.phraseStarts.allSatisfy { $0 % 8 == 0 })
        // The bare-length API keeps answering the same.
        #expect(PhraseDetector.phraseBars(samples: samples, sampleRate: 44_100, grid: grid) == found.bars)
    }

    @Test func phraseStartOffsetMovesTheStarts() throws {
        // Two bars of percussion intro, then eight-bar sections: phrase 1 begins on bar 2.
        let grid = BeatGrid(bpm: 120, firstBeat: 0, phraseStartBar: 2)
        let samples = sectionTrack(sectionBars: 8, bars: 64, bpm: 120, offsetBars: 2)
        let found = try #require(PhraseDetector.detectPhrases(samples: samples, sampleRate: 44_100, grid: grid))
        #expect(found.bars == 8)
        #expect(Array(found.phraseStarts.prefix(3)) == [2, 10, 18])
    }

    @Test func kickPatternChangesAreDetected() throws {
        let grid = BeatGrid(bpm: 120, firstBeat: 0)
        let samples = kickPatternTrack(sectionBars: 8, bars: 32, bpm: 120)
        let found = try #require(PhraseDetector.detectPhrases(samples: samples, sampleRate: 44_100, grid: grid))
        #expect(found.bars == 8)
    }

    @Test func kickOnsetsFollowTheDrumPattern() {
        let grid = BeatGrid(bpm: 120, firstBeat: 0)
        let samples = kickPatternTrack(sectionBars: 8, bars: 32, bpm: 120)
        let profiles = PhraseDetector.barProfiles(samples: samples, sampleRate: 44_100, grid: grid)
        #expect(profiles.kick.count > 24)
        // Bars 8-15 are half-time, bars 16-23 are four on the floor.
        let halfTime = profiles.kick[8..<16].reduce(0, +) / 8
        let fourOnTheFloor = profiles.kick[16..<24].reduce(0, +) / 8
        #expect(fourOnTheFloor > halfTime * 1.3)
    }

    @Test func shortAudioIsNotJudged() {
        let grid = BeatGrid(bpm: 120, firstBeat: 0)
        let samples = sectionTrack(sectionBars: 8, bars: 6, bpm: 120)
        #expect(PhraseDetector.phraseBars(samples: samples, sampleRate: 44_100, grid: grid) == nil)
        #expect(PhraseDetector.detectPhrases(samples: samples, sampleRate: 44_100, grid: grid) == nil)
    }
}
