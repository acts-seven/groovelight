import Foundation
import Testing
@testable import BeatKit
@testable import PlayerCore

/// The crossfade curves and the bass-swap timing: pure math, no audio device.
struct MixCurveTests {
    @Test func everyCurveStartsAtTheFirstDeckAndEndsAtTheSecond() {
        for curve in CrossfadeCurve.allCases {
            let start = curve.gains(at: 0)
            #expect(abs(start.outgoing - 1) < 1e-5, "\(curve) starts at \(start)")
            #expect(abs(start.incoming) < 1e-5, "\(curve) starts at \(start)")
            let end = curve.gains(at: 1)
            #expect(abs(end.outgoing) < 1e-5, "\(curve) ends at \(end)")
            #expect(abs(end.incoming - 1) < 1e-5, "\(curve) ends at \(end)")
            // Clamped outside 0...1.
            #expect(curve.gains(at: -1) == start)
            #expect(curve.gains(at: 2) == end)
        }
    }

    @Test func equalPowerKeepsThePowerConstant() {
        for step in 0...100 {
            let p = Double(step) / 100
            let gains = CrossfadeCurve.equalPower.gains(at: p)
            #expect(abs(gains.outgoing * gains.outgoing + gains.incoming * gains.incoming - 1) < 1e-4,
                    "cos^2 + sin^2 = 1 at \(p)")
        }
        // It is the cos/sin curve the app always used.
        let quarter = CrossfadeCurve.equalPower.gains(at: 0.25)
        #expect(abs(Double(quarter.outgoing) - cos(0.25 * .pi / 2)) < 1e-5)
        #expect(abs(Double(quarter.incoming) - sin(0.25 * .pi / 2)) < 1e-5)
    }

    @Test func linearAddsUpToOneAndFastCutMovesTheMidpoint() {
        let middle = CrossfadeCurve.linear.gains(at: 0.5)
        #expect(abs(middle.outgoing - 0.5) < 1e-5 && abs(middle.incoming - 0.5) < 1e-5)
        // The fast cut has already handed most of the level over at the midpoint.
        let fast = CrossfadeCurve.fastCut.gains(at: 0.5)
        #expect(abs(fast.outgoing - 0.25) < 1e-5 && abs(fast.incoming - 0.75) < 1e-5)
        #expect(fast.incoming > CrossfadeCurve.equalPower.gains(at: 0.5).incoming)
        // All curves only ever move forward.
        for curve in CrossfadeCurve.allCases {
            var previous = curve.gains(at: 0)
            for step in 1...100 {
                let gains = curve.gains(at: Double(step) / 100)
                #expect(gains.outgoing <= previous.outgoing + 1e-5)
                #expect(gains.incoming >= previous.incoming - 1e-5)
                previous = gains
            }
        }
    }

    @Test func bassSwapTradesInAShortWindowAroundTheMiddle() {
        // A 10 s fade: the trade takes 1 s, so 0.45...0.55 of the fade.
        #expect(BassSwapTiming.progress(at: 0, fadeLength: 10) == 0)
        #expect(BassSwapTiming.progress(at: 0.44, fadeLength: 10) == 0)
        #expect(abs(BassSwapTiming.progress(at: 0.5, fadeLength: 10) - 0.5) < 1e-9)
        #expect(BassSwapTiming.progress(at: 0.56, fadeLength: 10) == 1)
        #expect(BassSwapTiming.progress(at: 1, fadeLength: 10) == 1)
        // The cutoffs follow: untouched bass before the window, fully swapped after it.
        #expect(BassSwap.cutoffs(progress: BassSwapTiming.progress(at: 0.4, fadeLength: 10)) == BassSwap.cutoffs(progress: 0))
        #expect(BassSwap.cutoffs(progress: BassSwapTiming.progress(at: 0.6, fadeLength: 10)) == BassSwap.cutoffs(progress: 1))
        // A short fade clamps the trade to the fade itself (it then spans the whole fade).
        #expect(abs(BassSwapTiming.progress(at: 0.25, fadeLength: 0.5) - 0.25) < 1e-9)
        // Degenerate lengths behave.
        #expect(BassSwapTiming.progress(at: 0.4, fadeLength: 0) == 0)
        #expect(BassSwapTiming.progress(at: 0.6, fadeLength: 0) == 1)
    }
}
