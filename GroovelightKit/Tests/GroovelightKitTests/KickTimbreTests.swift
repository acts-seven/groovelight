import Foundation
import Testing
@testable import BeatKit

struct KickTimbreTests {
    @Test func aPitchedBassPedalWithAHatDoesNotPlaceAKickCue() {
        let rate = 44_100.0
        var samples = [Float](repeating: 0, count: Int(0.5 * rate))
        for i in samples.indices {
            let t = Double(i) / rate - 0.1
            guard t >= 0 else { continue }
            let tone = 0.5 * sin(2 * .pi * 108 * t) * min(1, t / 0.012)
            let hat = 0.3 * sin(2 * .pi * 8_245 * t) * exp(-t * 90)
            samples[i] = Float(tone + hat)
        }
        #expect(KickDetector.firstKick(samples: samples, sampleRate: rate) == nil)
    }

    @Test func hatAheadOfTheKickDoesNotMoveTheCueOrItsTerminalAttack() throws {
        let rate = 24_000.0
        var samples = [Float](repeating: 0, count: 80_000)
        let first = 0.73, period = 0.5
        for beat in 0..<5 {
            let kick = first + Double(beat)*period
            for i in Int((kick-0.03)*rate)..<Int((kick+0.21)*rate) {
                let t = Double(i)/rate - kick
                let hat = t + 0.026
                if hat >= 0 && hat < 0.016 {
                    samples[i] += Float(0.42 * sin(2 * .pi * 7_200 * hat) * exp(-185*hat))
                }
                if t >= 0 && t < 0.008 {
                    samples[i] += Float(0.34 * cos(2 * .pi * 3_200 * t) * exp(-360*t))
                }
                let body = t - 0.012
                if body >= 0 {
                    let sweep = 56*body + 2.6*(1-exp(-body/0.025))
                    samples[i] += Float(0.62 * sin(2 * .pi * sweep) * exp(-24*body))
                }
            }
        }
        let envelope = KickDetector.onsetEnvelope(samples: samples, sampleRate: rate)
        let cues = KickDetector.cueEdges(KickDetector.attackEdges(samples: samples, sampleRate: rate, envelope: envelope))
        #expect(abs(try #require(cues.first) - first) <= 0.008)
        #expect(abs(try #require(cues.last) - (first + 4*period)) <= 0.008)
    }

    @Test func recoveringAnEarlierCueNeedsTwoMatchingPhysicalDrums() {
        let rate = 12_000.0
        let times = [0.27,0.81,1.76]
        func material(_ unrelated: Bool) -> [Float] {
            var x = [Float](repeating: 0, count: Int(2*rate))
            for (i, t) in times.enumerated() {
                let start = Int((t*rate).rounded())
                for j in 0..<Int(0.14*rate) {
                    let u = Double(j)/rate
                    let tone = unrelated && i == 0 ? 108.0 : 57.0
                    let kick = cos(2 * .pi * (tone*u + 1.9*(1-exp(-u/0.020)))) * exp(-17*u)
                    let edge = 0.16 * cos(2 * .pi * 870*u) * exp(-280*u)
                    x[start+j] = Float(0.64*kick + edge)
                }
            }
            return x
        }
        let attacks = times.enumerated().map { i,t in
            KickDetector.Attack(time: t, strength: 0.2, isPercussive: i > 0, hasTransientAndBody: true)
        }
        func cue(_ x: [Float], _ set: [KickDetector.Attack], _ independent: [Double]) -> Double? {
            KickDetector.firstCue(samples: x, sampleRate: rate, attacks: set, independentOnsets: independent)
        }
        let drums = material(false)
        #expect(cue(drums, attacks, times) == times[0])
        #expect(cue(drums, Array(attacks.prefix(2)), times) == times[1])
        #expect(cue(drums, attacks, []) == times[1])
        #expect(cue(material(true), attacks, times) == times[1])
        #expect(KickDetector.cueEdges(attacks) == Array(times.dropFirst()))
    }

    @Test func independentKickFootCorrectsALateOpeningEnvelopeCue() {
        let rate = 12_000.0
        let times = [0.27,0.81,1.76]
        func material(_ unrelated: Bool) -> [Float] {
            var x = [Float](repeating: 0, count: Int(2*rate))
            for (i, t) in times.enumerated() {
                let start = Int((t*rate).rounded())
                for j in 0..<Int(0.14*rate) {
                    let u = Double(j)/rate
                    let tone = unrelated && i == 0 ? 108.0 : 57.0
                    let kick = cos(2 * .pi * (tone*u + 1.9*(1-exp(-u/0.020)))) * exp(-17*u)
                    let edge = 0.16 * cos(2 * .pi * 870*u) * exp(-280*u)
                    x[start+j] = Float(0.64*kick + edge)
                }
            }
            return x
        }
        let strict = times.enumerated().map { i,t in
            KickDetector.Attack(time: i == 0 ? t + 0.11 : t, strength: 0.2,
                                isPercussive: true, hasTransientAndBody: true)
        }

        #expect(KickDetector.firstCue(samples: material(false), sampleRate: rate, attacks: strict,
                                      independentOnsets: times) == times[0])
        #expect(KickDetector.firstCue(samples: material(true), sampleRate: rate, attacks: strict,
                                      independentOnsets: times) == times[0] + 0.11)
    }

    @Test func softSweepingKickWorksWithoutAHighClick() {
        let rate = 48_000.0
        let samples: [Float] = (0..<16_800).map { i in
            let t = Double(i) / rate - 0.07
            guard t >= 0 else { return 0 }
            let phase = 2 * Double.pi * (48 * t + 2.8 * (1 - exp(-t / 0.024)))
            return Float(0.07 * sin(phase) * exp(-t * 17))
        }
        let first = KickDetector.firstKick(samples: samples, sampleRate: rate)
        #expect(first.map { abs($0 - 0.07) < 0.006 } == true)
    }
}
