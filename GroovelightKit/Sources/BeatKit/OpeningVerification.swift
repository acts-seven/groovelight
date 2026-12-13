import Foundation

/// An audit of the audible entry used by the player. All offsets are region-relative
/// seconds. Missing evidence is explicit, including partial excerpts and silence.
public struct OpeningVerification: Codable, Hashable, Sendable {
    public let cue: Double
    public let bpm: Double
    public let beatsPerBar: Int
    public let beatCount: Int
    public let matchedBeats: Int
    public let signedErrors: [Double?]
    public let quarterSupport: [Int]
    public let quarterMedians: [Double?]
    public let earlyMedianSignedError: Double?
    public let lateMedianSignedError: Double?
    public let drift: Double?
    public let p95AbsoluteError: Double?
    public let openingTrend: TimingTrend?
    public let trackTrend: TimingTrend?
    public let complete: Bool
    public var landmarkMethod: String?
    public var trackBeatEvidence: TrackBeatEvidence?
    public let isVerified: Bool

    public static let bars = 16

    /// The same inclusive boundary and attack tolerance for analysis and playback.
    public static func cue(grid: BeatGrid, firstKick: Double?, phrase: Bool) -> Double {
        let earliest = max(0, (firstKick ?? 0) - 0.035)
        let boundary = phrase ? grid.phraseBoundary(atOrAfter: earliest) : grid.barBoundary(atOrAfter: earliest)
        if let firstKick, firstKick >= 0, abs(firstKick - boundary) <= 0.035 { return firstKick }
        return max(0, boundary)
    }

    /// Assign an independently observed attack to its nearest expected beat. The matching
    /// radius intentionally exceeds the pass tolerance; a 70 ms error must remain visible.
    public static func measure(grid: BeatGrid, cue: Double, duration: Double, onsets: [Double], trackTrend: TimingTrend?, sampleRate: Double, observedKicks: [Double]? = nil) -> Self {
        let period = grid.secondsPerBeat
        guard (1...32).contains(grid.beatsPerBar), period.isFinite, period > 0, cue.isFinite,
              grid.firstBeat.isFinite, duration.isFinite, duration > 0, sampleRate.isFinite, sampleRate > 0 else {
            return Self(cue: cue, bpm: grid.bpm, beatsPerBar: grid.beatsPerBar, beatCount: 0, matchedBeats: 0,
                        signedErrors: [], quarterSupport: [], quarterMedians: [], earlyMedianSignedError: nil,
                        lateMedianSignedError: nil, drift: nil, p95AbsoluteError: nil, openingTrend: nil,
                        trackTrend: nil, complete: false, isVerified: false)
        }
        let count = grid.beatsPerBar * bars
        var errors = [Double?](repeating: nil, count: count)
        let radius = min(0.120, period * 0.30)
        for onset in onsets where onset >= cue - radius && onset <= cue + Double(count - 1) * period + radius {
            let index = Int(((onset - cue) / period).rounded())
            guard errors.indices.contains(index) else { continue }
            let error = onset - (cue + Double(index) * period)
            if abs(error) <= radius && abs(error) < abs(errors[index] ?? .infinity) { errors[index] = error }
        }
        let observed = errors.compactMap { $0 }
        let quarter = count / 4
        var support: [Int] = []
        var medians: [Double?] = []
        for start in stride(from: 0, to: count, by: quarter) {
            let hits = errors[start..<start + quarter].compactMap { $0 }.sorted()
            support.append(hits.count)
            medians.append(hits.isEmpty ? nil : (hits[(hits.count - 1) / 2] + hits[hits.count / 2]) / 2)
        }
        let first = medians[0], last = medians[3]
        let drift = first.flatMap { a in last.map { $0 - a } }
        let absolute = observed.map(abs).sorted()
        let p95 = absolute.isEmpty ? nil : absolute[Int(ceil(Double(absolute.count) * 0.95)) - 1]
        let complete = cue + Double(count) * period <= duration + 0.001
        let timed = errors.enumerated().compactMap { index, value in
            value.map { (beat: index, residual: $0) }
        }
        // The independent kick detections were made before any beat or template fit.
        // Their first and terminal attacks must both corroborate this particular span.
        func detectedResidual(at time: Double) -> Double? {
            let candidates = (observedKicks ?? onsets).lazy.filter { abs($0-time) <= 0.035 }
            return candidates.min { abs($0-time) < abs($1-time) }.map { $0-time }
        }
        let openingTrend = TimingTrend.measure(timed, first: 0, last: count - 1, period: period,
                                              beatsPerBar: grid.beatsPerBar, sampleRate: sampleRate,
                                              detectedEndpoints: (detectedResidual(at: cue), detectedResidual(at: cue + Double(count-1)*period)))
        let valid = openingTrend?.verified == true && trackTrend?.verified == true && complete && observed.count * 8 >= count * 5 && support.allSatisfy { $0 * 2 >= quarter }
            && medians.allSatisfy { abs($0 ?? .infinity) <= 0.015 }
            && (p95 ?? .infinity) <= 0.035 && abs(drift ?? .infinity) <= 0.001
        return Self(cue: cue, bpm: grid.bpm, beatsPerBar: grid.beatsPerBar, beatCount: count,
                    matchedBeats: observed.count, signedErrors: errors, quarterSupport: support,
                    quarterMedians: medians, earlyMedianSignedError: first, lateMedianSignedError: last,
                    drift: drift, p95AbsoluteError: p95, openingTrend: openingTrend, trackTrend: trackTrend, complete: complete, isVerified: valid)
    }
}

/// Validation landmarks, extracted without using the tempo fit, grid, or the kick
/// detector's event list. Find low-band body rises and independently trace the foot in
/// the raw audio. A strong upper-band subdivision without a following body is ignored.
public enum OpeningOnsets {
    public static func extract(_ samples: [Float], sampleRate: Double) -> [Double] {
        candidates(samples, sampleRate: sampleRate).compactMap(\.precise)
    }

    public static func candidates(_ samples: [Float], sampleRate: Double) -> [(coarse: Double, precise: Double?)] {
        guard sampleRate.isFinite, sampleRate >= 2_000, samples.count > 512 else { return [] }
        let hop = max(1, Int((sampleRate * 0.002).rounded()))
        let step = Double(hop) / sampleRate
        let frames = samples.count / hop
        guard frames >= 12 else { return [] }
        let aHigh = 1 - exp(-2 * Double.pi * 38 / sampleRate)
        let aLow = 1 - exp(-2 * Double.pi * 145 / sampleRate)
        var low = 0.0, high = 0.0, body = 0.0
        var energy = [Double](repeating: 0, count: frames)
        var full = energy
        for f in 0..<frames {
            var b = 0.0, w = 0.0
            for i in f * hop..<(f + 1) * hop {
                let x = Double(samples[i])
                high += aHigh * (x - high)
                low += aLow * ((x - high) - low)
                body += aLow * (low - body)
                b += body * body
                w += x * x
            }
            energy[f] = sqrt(b / Double(hop))
            full[f] = sqrt(w / Double(hop))
        }
        // Symmetric 10 ms smoothing and a 16 ms rise accent the front of a bass body.
        var smoothed = energy
        for f in 2..<(frames - 2) {
            smoothed[f] = (energy[f-2] + 2 * energy[f-1] + 3 * energy[f] + 2 * energy[f+1] + energy[f+2]) / 9
        }
        var rise = [Double](repeating: 0, count: frames)
        for f in 0..<frames { rise[f] = max(0, smoothed[f] - (f >= 8 ? smoothed[f-8] : 0)) }
        var found: [(frame: Int, score: Double, foot: Int)] = []
        let block = max(1, Int(1 / step))
        for start in stride(from: 0, to: frames, by: block) {
            let local = rise[max(0, start-block)..<min(frames, start+2*block)].sorted()
            let threshold = max(0.003, local[local.count * 96 / 100] * 0.35)
            for f in start..<min(frames, start+block) {
                let score = rise[f]
                guard score >= threshold, (f == 0 || score > rise[f-1]),
                      (f+1 == frames || score >= rise[f+1]) else { continue }
                let pre = max(0, f - 22), end = min(frames-1, f + 11)
                let floor = f < 8 ? 0 : max(0, smoothed[pre...f].min() ?? 0)
                let crest = smoothed[f...end].max() ?? 0
                guard crest - floor >= max(0.004, floor * 0.35),
                      smoothed[f...end].filter({ $0 > floor + 0.18 * (crest-floor) }).count >= 4 else { continue }
                let crossing = floor + max(0.001, (crest - floor) * 0.10)
                var foot = f
                while foot > pre, smoothed[foot] > crossing { foot -= 1 }
                // Recover a broadband click just ahead of the bass body when the local
                // background is quiet enough to identify a distinct edge in the PCM.
                let before = max(0, foot - 8)
                let background = before > 0 ? (full[max(0,before-5)...before].min() ?? 0) : 0
                let level = background + max(0.002, (crest-floor) * 0.10)
                if before == 0 || full[before] < level {
                    for i in before...foot where full[i] >= level { foot = i; break }
                }
                if let previous = found.last, Double(f - previous.frame) < 0.09 / step {
                    if score > previous.score { found[found.count - 1] = (f, score, foot) }
                } else { found.append((f, score, foot)) }
            }
        }
        // A coarse envelope timestamp alone cannot verify a 1 ms drift bound.
        return found.map { hit in
            let coarse = Double(hit.foot)*step
            return (coarse, TransientFoot.time(in: samples, rate: sampleRate, near: coarse))
        }
    }
}
