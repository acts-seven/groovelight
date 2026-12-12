import Foundation
import Testing
@testable import BeatKit

/// Tuning compensation, the keyness * stability confidence, and the segmented (modulation) detection.
struct KeyDetectorAnalysisTests {
    /// A sustained chord: a few sine waves at the notes' exact frequencies, optionally detuned in semitones.
    static func chord(_ notes: [Int], seconds: Double = 8, sampleRate: Double = 44_100, detune: Double = 0) -> [Float] {
        var samples = [Float](repeating: 0, count: Int(seconds * sampleRate))
        for note in notes {
            let frequency = 440 * pow(2, (Double(note - 69) + detune) / 12)
            for i in samples.indices {
                // A gentle tremolo makes the tone more like an instrument than an endless sine.
                let envelope = 0.7 + 0.3 * sin(Double(i) / sampleRate * 2 * Double.pi * 0.7)
                samples[i] += Float(sin(Double(i) / sampleRate * 2 * Double.pi * frequency) * envelope / Double(notes.count))
            }
        }
        return samples
    }

    @Test func estimatesTuningFromDetunedPeaks() throws {
        let tuning = try #require(KeyDetector.estimateTuning(samples: Self.chord([69, 73, 76], detune: 0.3),
                                                             sampleRate: 44_100))
        #expect(abs(tuning - 0.3) < 0.1, "estimated \(tuning) semitones for a 0.3 detune")
        #expect(tuning >= -0.5 && tuning < 0.5)
    }

    @Test func tunedChromaSurvivesHeavyDetuning() throws {
        // At 0.47 semitones every peak is further from its semitone than the 0.45 gate allows, so this
        // chord is only found if the tuning estimate is applied before matching.
        let estimate = try #require(KeyDetector.detect(samples: Self.chord([69, 73, 76], detune: 0.47),
                                                       sampleRate: 44_100))
        #expect(estimate.key == MusicalKey(tonic: 9, isMinor: false), "got \(estimate.key.display)")
    }

    @Test func confidenceIsKeynessTimesStability() throws {
        // A steady chord is stable across windows and almost entirely pitched.
        let steady = try #require(KeyDetector.diagnose(samples: Self.chord([69, 72, 76], seconds: 16), sampleRate: 44_100))
        #expect(steady.stability > 0.99) // one key in every window
        #expect(steady.keyness > 0.8)    // a chord is almost all pitched energy

        // A quarter of the track is a distant key, so the windows disagree where it changes.
        let modulating = Self.chord([69, 72, 76], seconds: 12) + Self.chord([66, 70, 73], seconds: 4) // A minor, then F♯ major
        let changing = try #require(KeyDetector.diagnose(samples: modulating, sampleRate: 44_100))
        #expect(changing.stability < 1)

        // The public confidence is exactly that product.
        let estimate = try #require(KeyDetector.detect(samples: Self.chord([69, 72, 76], seconds: 16), sampleRate: 44_100))
        #expect(abs(estimate.confidence - steady.keyness * steady.stability) < 1e-9)
        #expect(estimate.confidence > 0.5)
    }

    @Test func findsKeyRegionsWhenTheTrackModulates() {
        let samples = Self.chord([69, 72, 76], seconds: 12) + Self.chord([66, 70, 73], seconds: 12) // A minor, then F♯ major
        let regions = KeyDetector.detectRegions(samples: samples, sampleRate: 44_100)
        #expect(regions.count >= 2)
        #expect(regions.contains { $0.key == MusicalKey(tonic: 9, isMinor: true) })
        #expect(regions.contains { $0.key == MusicalKey(tonic: 6, isMinor: false) })
        for region in regions { #expect(region.end > region.start) }
    }

    @Test func aSteadyTrackHasNoKeyRegions() {
        let regions = KeyDetector.detectRegions(samples: Self.chord([69, 72, 76], seconds: 24), sampleRate: 44_100)
        #expect(regions.isEmpty) // one key throughout: nothing to show
    }

    @Test func tooLittleAudioHasNoRegions() {
        #expect(KeyDetector.detectRegions(samples: [Float](repeating: 0, count: 44_100), sampleRate: 44_100).isEmpty)
    }
}
