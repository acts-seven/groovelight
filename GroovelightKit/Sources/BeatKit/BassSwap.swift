import Foundation

/// The classic DJ bass swap: the outgoing song keeps the low end early and loses it as the fade
/// progresses, while the incoming song comes in without bass and gains it. Pure math so the curve
/// can be tested without an audio engine.
public enum BassSwap {
    /// Low-pass cutoff for the outgoing deck and high-pass cutoff for the incoming deck, in Hz,
    /// at a fade progress of 0...1.
    public static func cutoffs(progress: Double) -> (outgoingLowPass: Double, incomingHighPass: Double) {
        let p = min(max(progress, 0), 1)
        return (200 + 19_800 * (1 - p) * (1 - p), 20 + 3_000 * (1 - p) * (1 - p) * (1 - p))
    }
}
