import Foundation

/// Drift (seconds) is the change in alignment; a constant phase offset is reported
/// independently. The uncertainty is empirical slope spread plus two native samples.
public struct TimingTrend: Codable, Hashable, Sendable {
    public let firstBeat: Int
    public let lastBeat: Int
    public let supportedBars: Int
    public let firstSupportedBeat: Int
    public let lastSupportedBeat: Int
    public let firstSignedResidual: Double
    public let lastSignedResidual: Double
    public let lastMinusOpeningMedian: Double
    /// Residual change of the first and final independently detected kick, seconds.
    /// Nil indicates a missing endpoint or an endpoint outside the beat's attack.
    public let detectedEndpointChange: Double?
    /// Uses the literal terminal beat, independent of the robust interior estimates.
    public var firstToLastResidualChange: Double { lastSignedResidual - firstSignedResidual }
    public let projectedDrift: Double
    public let uncertainty: Double
    public let endpointChange: Double
    public let worstExcursion: Double
    public let verified: Bool

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    static func measure(_ points: [(beat: Int, residual: Double)], first: Int, last: Int,
                        period: Double, beatsPerBar: Int, sampleRate: Double,
                        detectedEndpoints: (first: Double?, last: Double?)) -> Self? {
        guard sampleRate > 0, last - first >= 8 * beatsPerBar - 1 else { return nil }
        let early = points.filter { $0.beat < first + 4 * beatsPerBar }
        let late = points.filter { $0.beat > last - 4 * beatsPerBar }
        guard early.count >= 2 * beatsPerBar, late.count >= 2 * beatsPerBar else { return nil }
        guard let firstObserved = early.min(by: { $0.beat < $1.beat }),
              let lastObserved = late.max(by: { $0.beat < $1.beat }) else { return nil }
        let openingMedian = median(early.map(\.residual))
        let endpointChange = median(late.map(\.residual)) - openingMedian
        let terminalResidual = lastObserved.residual - openingMedian
        // Confirm the same physical attacks with the independent kick detector.
        // A syncopated final kick cannot be replaced by a closer-to-grid kick.
        let detectedChange: Double?
        if let initial = detectedEndpoints.first, let final = detectedEndpoints.last,
           abs(initial) <= 0.035, abs(final) <= 0.035,
           abs(initial-firstObserved.residual) <= 0.015, abs(final-lastObserved.residual) <= 0.015 {
            detectedChange = final-initial
        } else {
            detectedChange = nil
        }
        let span = Double(last-first) * period
        let bars = Dictionary(grouping: points) { ($0.beat - first) / beatsPerBar }
        let groups = bars.keys.sorted().compactMap { bar -> (x: Double, y: Double)? in
            guard let points = bars[bar], points.count >= max(2, beatsPerBar/2) else { return nil }
            return (median(points.map { Double($0.beat-first) * period }), median(points.map(\.residual)))
        }
        guard groups.count >= 8 else { return nil }
        let step = max(1, (groups.count + 62) / 64)
        var anchors = stride(from: 0, to: groups.count, by: step).map { groups[$0] }
        if anchors.last?.x != groups.last?.x, let last = groups.last { anchors.append(last) }
        var slopes: [Double] = []
        for i in anchors.indices {
            for other in anchors[(i+1)...] where other.x-anchors[i].x >= span * 0.40 {
                slopes.append((other.y-anchors[i].y) / (other.x-anchors[i].x) * span)
            }
        }
        guard slopes.count >= 4 else { return nil }
        slopes.sort()
        let drift = median(slopes)
        let uncertainty = max(drift-slopes[Int(Double(slopes.count-1)*0.10)],
                              slopes[Int(ceil(Double(slopes.count-1)*0.90))]-drift) + 2/sampleRate
        // Separate phase excursions (e.g. a tempo change that later returns to the
        // original grid) from net slope. Require sufficient local support per quartile.
        let bins = Dictionary(grouping: groups) { min(3, Int(4 * $0.x / span)) }
        let centers = (0..<4).compactMap { bin -> Double? in
            guard let group = bins[bin], group.count >= 2 else { return nil }
            return median(group.map(\.y))
        }
        guard centers.count == 4 else { return nil }
        let excursion = (centers.max() ?? 0) - (centers.min() ?? 0)
        return Self(firstBeat: first, lastBeat: last, supportedBars: groups.count,
                    firstSupportedBeat: firstObserved.beat, lastSupportedBeat: lastObserved.beat,
                    firstSignedResidual: firstObserved.residual, lastSignedResidual: lastObserved.residual,
                    lastMinusOpeningMedian: terminalResidual, detectedEndpointChange: detectedChange,
                    projectedDrift: drift, uncertainty: uncertainty, endpointChange: endpointChange,
                    worstExcursion: excursion,
                    verified: abs(drift) + uncertainty <= 0.001 && abs(endpointChange) <= 0.001 && excursion <= 0.001
                        && firstObserved.beat == first && lastObserved.beat == last && abs(terminalResidual) <= 0.001
                        && abs(lastObserved.residual-firstObserved.residual) + uncertainty <= 0.001
                        && abs(detectedChange ?? .infinity) + uncertainty <= 0.001)
    }

    public static func throughLast(grid: BeatGrid, firstKick: Double?, lastKick: Double?,
                                   onsets: [Double], sampleRate: Double) -> Self? {
        let period = grid.secondsPerBeat
        guard let firstKick, let lastKick, firstKick < lastKick, period.isFinite, period > 0,
              (1...32).contains(grid.beatsPerBar), sampleRate.isFinite, sampleRate > 0,
              let first = Int(exactly: ((firstKick-grid.firstBeat)/period).rounded()),
              let last = Int(exactly: ((lastKick-grid.firstBeat)/period).rounded()),
              last >= first, !last.subtractingReportingOverflow(first).overflow else { return nil }
        var matches = [Int: Double]()
        for time in onsets {
            guard let beat = Int(exactly: ((time-grid.firstBeat)/period).rounded()), (first...last).contains(beat) else { continue }
            let error = time-grid.beatTime(beat)
            if abs(error) <= min(0.12,period * 0.30), abs(error) < abs(matches[beat] ?? .infinity) { matches[beat] = error }
        }
        return measure(matches.map { (beat: $0.key, residual: $0.value) },
                       first: first, last: last, period: period, beatsPerBar: grid.beatsPerBar, sampleRate: sampleRate,
                       detectedEndpoints: (firstKick-grid.beatTime(first), lastKick-grid.beatTime(last)))
    }
}

/// Refines a coarse front to a native PCM sample using short-time power. The rise must
/// be distinct from its local background; a visually smooth or already loud region
/// has no defensible sub-millisecond edge.
enum TransientFoot {
    static func time(in samples: [Float], rate: Double, near time: Double) -> Double? {
        let center = Int((time * rate).rounded())
        let begin = max(0, center - Int(0.003 * rate))
        let end = min(samples.count, center + Int(0.005 * rate))
        let width = max(2, Int(0.00035 * rate))
        guard end-begin > 3*width else { return nil }
        var power = [Double](repeating: 0, count: end-begin+1)
        for n in begin..<end {
            let x = Double(samples[n])
            power[n-begin+1] = power[n-begin] + x*x
        }
        let energies = (0..<(power.count-width)).map { (power[$0+width]-power[$0])/Double(width) }
        guard let peak = energies.max(), peak >= 1e-6 else { return nil }
        let base = begin == 0 ? 0.0 : energies.prefix(width).min() ?? 0
        guard peak > 1.9*base + 1e-6 else { return nil }
        let threshold = base + max(1e-6, 0.022*(peak-base))
        guard let index = energies.firstIndex(where: { $0 >= threshold }) else { return nil }
        if index == 0 && begin > 0 { return nil }
        // The window is forward-looking; locate the first rising sample in that window.
        let level = sqrt(threshold)
        let left = begin + index
        guard let attack = (left..<min(end,left+width)).first(where: { abs(Double(samples[$0])) >= level }) else { return nil }
        return Double(attack)/rate
    }
}
