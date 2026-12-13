import Foundation

/// Times are in seconds from the start of the playable region, including embedded cue tracks.
public struct PulseWindow: Codable, Sendable, Equatable {
    public let start: Double
    public let duration: Double
    public let observedBPM: Double?
    /// An independently measured broadband beat near the middle of this window.
    public let observedBeat: Double?
    public let kickTimes: [Double]
    public let kickStrengths: [Double]?
    public var medianSignedError: Double?
    public var p90AbsoluteError: Double?
    public var matchedBeatFraction: Double?

    public init(start: Double, duration: Double, observedBPM: Double?, kickTimes: [Double], kickStrengths: [Double]? = nil, observedBeat: Double? = nil) {
        self.start = start
        self.duration = duration
        self.observedBPM = observedBPM
        self.observedBeat = observedBeat
        self.kickTimes = kickTimes
        self.kickStrengths = kickStrengths
    }
    /// Recompute diagnostics against the final tempo and phase after any fine fit.
    public func measured(bpm: Double, phase: Double) -> PulseWindow {
        var result = self
        let period = 60/bpm
        var residuals: [Int: Double] = [:]
        for time in kickTimes {
            let beat = Int(((time-phase)/period).rounded())
            let error = time-phase-Double(beat)*period
            if abs(error) < abs(residuals[beat] ?? .infinity) { residuals[beat] = error }
        }
        let signed = residuals.values.sorted()
        guard signed.count >= 5 else { return result }
        let absolute = signed.map(abs).sorted()
        result.medianSignedError = signed[signed.count/2]
        result.p90AbsoluteError = absolute[Int(Double(absolute.count-1)*0.9)]
        let span = (kickTimes.last ?? 0) - (kickTimes.first ?? 0)
        let expected = max(1,1+span/period)
        result.matchedBeatFraction = min(1,Double(absolute.filter { $0 <= 0.035 }.count)/expected)
        return result
    }

}

public enum GridStability: String, Codable, Sendable { case stable, drifting, insufficient }

public enum TrackPulse {
    /// Fits the period and phase jointly to multiple widely separated sections. A histogram
    /// peak describes recurrent attacks, even with additional offbeat and syncopated hits.
    public static func fit(_ source: [PulseWindow]) -> (BeatGrid?, GridStability, [PulseWindow]) {
        let windows = source.filter { $0.kickTimes.count >= 6 }
        let localTempos = windows.compactMap(\.observedBPM)
        guard !localTempos.isEmpty else { return (nil, .insufficient, source) }
        let attacks = windows.flatMap { window -> [(Double, Double)] in
            guard let strengths = window.kickStrengths, strengths.count == window.kickTimes.count else {
                return window.kickTimes.map { ($0, 1) }
            }
            let sorted = strengths.sorted()
            let typical = max(0.000001, sorted[sorted.count * 3 / 4])
            return zip(window.kickTimes, strengths).map { ($0, min(2, max(0.12, $1 / typical))) }
        }
        let totalWeight = attacks.reduce(0.0) { $0 + $1.1 }
        let activeSeconds = windows.reduce(0.0) { sum, window in
            sum + max(0, (window.kickTimes.last ?? 0) - (window.kickTimes.first ?? 0))
        }
        var bestScore = -Double.infinity
        var bestBPM = 0.0
        var bestPhase = 0.0
        // Vote for a metrical level before fine tuning. Twos and thirds are plausible
        // subdivisions; requiring independent section agreement prevents one busy intro dominating.
        let centers = Set(localTempos.flatMap { tempo in
            [tempo / 2, tempo, tempo * 2].filter { (60...200).contains($0) }.map { Int(($0 * 2).rounded()) }
        }).sorted()
        var tested = Set<Int>()
        for center in centers {
            let centerBPM = Double(center) / 2
            let range = max(1.3, centerBPM * 0.009)
            for tick in Int((centerBPM - range) * 100)...Int((centerBPM + range) * 100) {
                guard tested.insert(tick).inserted else { continue }
                let bpm = Double(tick) / 100
                let period = 60 / bpm
                // Equal milliseconds per bucket at every tempo. A fixed bucket count
                // lets a half-tempo candidate collect twice as much timing error.
                let bins = max(16, Int((period / 0.009).rounded()))
                var counts = [Double](repeating: 0, count: bins)
                for (time, strength) in attacks {
                    let cycles = time / period
                    counts[Int(((cycles - floor(cycles)) * Double(bins)).rounded()) % bins] += strength
                }
                // A repeated bass figure can sit exactly on the offbeat for minutes.
                // Compare its phase with independently measured broadband beat positions
                // across sections. Use a local tempo only at its observed metrical level.
                var broadband = [Int](repeating: 0, count: bins)
                var direct = 0
                for window in windows {
                    guard let local = window.observedBPM, let observation = window.observedBeat,
                          abs(local - bpm) < bpm * 0.012 else { continue }
                    let cycles = observation / period
                    broadband[Int(((cycles - floor(cycles)) * Double(bins)).rounded()) % bins] += 1
                    direct += 1
                }
                var peak = 0.0, bucket = 0
                for i in 0..<bins {
                    let mass = counts[i] + 0.8 * (counts[(i+1)%bins] + counts[(i+bins-1)%bins])
                        + 0.35 * (counts[(i+2)%bins] + counts[(i+bins-2)%bins])
                    var votes = 0
                    if direct >= 2, mass / totalWeight > 3.5 / Double(bins) {
                        for shift in -5...5 { votes += broadband[(i + bins + shift) % bins] }
                    }
                    let agreement = Double(votes) / Double(windows.count)
                    let combined = mass + totalWeight * 0.30 * agreement * agreement
                    if combined > peak { peak = combined; bucket = i }
                }
                // A weakly populated phase need not win just because of one octave guess.
                let support = localTempos.reduce(0.0) { sum, local in
                    sum + exp(-0.5 * pow((local - bpm) / max(0.4, 0.005 * bpm), 2))
                } / Double(localTempos.count)
                let excess = max(0, peak / totalWeight - 3.3 / Double(bins))
                let coverage = min(1, peak * period / max(1, activeSeconds))
                let score = excess * (0.65 + 0.35 * coverage) * (0.82 + 0.18 * support)
                if score > bestScore { bestScore = score; bestBPM = bpm; bestPhase = Double(bucket) * period / Double(bins) }
            }
        }
        guard bestBPM > 0 else { return (nil, .insufficient, source) }
        // The scan's 0.01 BPM bins locate the correct period. Fit residual phase against
        // absolute time across separated sections to remove the remaining rounding drift.
        let coarsePeriod = 60 / bestBPM
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return (sorted[(sorted.count-1)/2] + sorted[sorted.count/2]) / 2
        }
        let centersAndErrors = windows.compactMap { window -> (time: Double, error: Double)? in
            let hits = window.kickTimes.compactMap { t -> (Double, Double)? in
                let beat = ((t-bestPhase)/coarsePeriod).rounded()
                let error = t-bestPhase-beat*coarsePeriod
                return abs(error) < 0.032 ? (bestPhase+beat*coarsePeriod, error) : nil
            }
            guard hits.count >= 8 else { return nil }
            return (median(hits.map(\.0)), median(hits.map(\.1)))
        }
        if centersAndErrors.count >= 3, let first = centersAndErrors.first, let last = centersAndErrors.last {
            let span = last.time-first.time
            var slopes = [Double]()
            for i in centersAndErrors.indices {
                for other in centersAndErrors[(i+1)...] where other.time-centersAndErrors[i].time >= max(16, 0.4*span) {
                    slopes.append((other.error-centersAndErrors[i].error)/(other.time-centersAndErrors[i].time))
                }
            }
            if !slopes.isEmpty {
                let slope = median(slopes)
                let intercept = median(centersAndErrors.map { $0.error - slope*$0.time })
                if abs(slope)*span < 0.060 && abs(intercept) < 0.035 {
                    let finePeriod = coarsePeriod * (1+slope)
                    bestBPM = 60 / finePeriod
                    bestPhase = (bestPhase * (1+slope) + intercept).truncatingRemainder(dividingBy: finePeriod)
                    if bestPhase < 0 { bestPhase += finePeriod }
                }
            }
        }
        let period = 60 / bestBPM
        var windowsWithPulse = 0
        var conflicting = false
        var aligned = 0
        let measured = source.map { window -> PulseWindow in
            let result = window.measured(bpm: bestBPM, phase: bestPhase)
            guard let fraction = result.matchedBeatFraction else { return result }
            let span = (window.kickTimes.last ?? 0) - (window.kickTimes.first ?? 0)
            if let local = window.observedBPM, span >= 4 {
                // The track may contain syncopation or a breakdown with only a few kicks.
                // Judge the phase of the recurring pulse; offbeat notes need not coincide
                // with the grid. A different repeating phase or tempo is positive conflict.
                let localPeriod = 60 / local
                let bins = max(8, Int((localPeriod / 0.025).rounded()))
                var phases = [Int](repeating: 0, count: bins)
                for t in window.kickTimes {
                    let cycles = t / localPeriod
                    phases[Int(((cycles - floor(cycles)) * Double(bins)).rounded()) % bins] += 1
                }
                let strongest = phases.indices.map { phases[$0] + phases[($0 + 1) % bins] }.max() ?? 0
                let excess = Double(strongest) / Double(window.kickTimes.count) - 2 / Double(bins)
                if excess < 0.10 { return result } // No clear alternate local pulse to validate.
                windowsWithPulse += 1
                let octaveError = [local, local / 2, local * 2].map { abs($0 - bestBPM) }.min() ?? .infinity
                let tempoAgrees = octaveError <= max(0.8, bestBPM * 0.009)
                let randomHits = min(1, Double(window.kickTimes.count) * 0.070 / max(span, 1))
                let supported = fraction >= max(0.25, randomHits + 0.10)
                    && abs(result.medianSignedError ?? 1) <= 0.035
                if supported && tempoAgrees {
                    aligned += 1
                } else if !tempoAgrees || (fraction < randomHits + 0.07 && abs(result.medianSignedError ?? 0) > 0.045) {
                    conflicting = true
                }
            }
            return result
        }
        let directPhases = windows.compactMap { window -> Double? in
            guard let local = window.observedBPM, let observation = window.observedBeat,
                  abs(local - bestBPM) < bestBPM * 0.012 else { return nil }
            let cycles = (observation - bestPhase) / period
            return abs(cycles - cycles.rounded())
        }
        if directPhases.count >= 3, directPhases.filter({ $0 > 0.34 }).count * 3 >= directPhases.count * 2 {
            conflicting = true
        }
        let confident = !conflicting && aligned >= 2 && Double(aligned) / Double(max(1, windowsWithPulse)) >= 0.85
        let stability: GridStability = confident ? .stable : (conflicting && windowsWithPulse >= 2 ? .drifting : .insufficient)
        let confidence = Double(aligned) / Double(max(1, windowsWithPulse)) * (confident ? 1 : 0.55)
        return (BeatGrid(bpm: bestBPM, firstBeat: bestPhase, confidence: confidence), stability, measured)
    }
}
