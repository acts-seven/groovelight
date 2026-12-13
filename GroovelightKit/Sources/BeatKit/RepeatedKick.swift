import Foundation

/// Independent repeated-kick landmarks. A matched waveform can be localized more
/// precisely than the energy rise in a busy mix. Correlation is computed across the
/// actual audio at 4 kHz, with a fractional-sample fit around the peak.
public enum RepeatedKick {
    public struct Landmark: Sendable {
        let time: Double
        let waveform: [Float]
        let strength: Double
    }

    private static let rate = 4_000.0
    private static let padding = 52
    private static let length = 96

    public static func capture(samples: [Float], sampleRate: Double, times: [Double], offset: Double, from: Double) -> [Landmark] {
        times.compactMap { t in
            guard offset+t >= from else { return nil }
            // Leave room to locate a shifted transient on either side of its coarse foot.
            let begin = t - Double(padding+8)/rate
            var buffer = [Float]()
            buffer.reserveCapacity(length + 2*padding)
            var energy = 0.0
            for i in 0..<(length + 2*padding) {
                let x = (begin+Double(i)/rate)*sampleRate
                let ix = Int(floor(x))
                let end = Int(floor(x+sampleRate/rate))
                var sum: Float = 0
                if ix >= 0, end <= samples.count, end > ix {
                    for j in ix..<end { sum += samples[j] }
                    sum /= Float(end-ix)
                }
                buffer.append(sum)
                if (padding..<padding+length).contains(i) { energy += Double(sum*sum) }
            }
            guard energy > 0.001 else { return nil }
            return Landmark(time: offset+t, waveform: buffer, strength: energy)
        }
    }

    /// Match to a fixed interior template, never to the closest grid line. A single
    /// isolated peak is required to distinguish a repeated drum attack from pitched bass.
    private static func shift(_ template: [Float], _ norm: Double, _ candidate: Landmark) -> Double? {
        let b = candidate.waveform
        var rms = 0.0
        for value in b.prefix(length) { rms += Double(value*value) }
        var scores = [Double](repeating: 0, count: 2*padding+1)
        var peak = 0.0, best = 0
        for lag in scores.indices {
            var dot: Float = 0
            for j in template.indices { dot += template[j]*b[lag+j] }
            if rms > 0.000001 {
                let r = Double(dot)/sqrt(norm*rms)
                scores[lag] = r
                if r > peak { peak = r; best = lag }
            }
            if lag < 2*padding { rms += Double(b[lag+length]*b[lag+length]-b[lag]*b[lag]) }
        }
        guard peak >= 0.91, best > 0, best < scores.count-1 else { return nil }
        let rival = scores.indices.lazy.filter { abs($0-best) >= 6 }.map { scores[$0] }.max() ?? 0
        guard peak-rival >= 0.035 else { return nil }
        let left = scores[best-1], right = scores[best+1]
        let den = 2*(left-2*peak+right)
        let fraction = abs(den) > 1e-12 ? max(-0.5,min(0.5,(left-right)/den)) : 0
        return (Double(best-padding)+fraction)/rate
    }

    public struct Evidence: Sendable {
        public var grid: BeatGrid
        /// Training landmarks are excluded from this independent evaluation set.
        public var times: [Double]
    }

    public static func evidence(grid: BeatGrid, landmarks: [Landmark], firstKick: Double, lastKick: Double,
                                allowRefinement: Bool, periodOnly: Bool = false) -> Evidence? {
        let span = lastKick-firstKick, period = grid.secondsPerBeat
        guard span.isFinite, period.isFinite, period > 0, span > 24*period,
              (1...32).contains(grid.beatsPerBar), (1...256).contains(grid.barsPerPhrase),
              landmarks.count >= 32 else { return nil }
        let candidates = landmarks.filter { abs(grid.offset(at: $0.time)) < min(0.10,0.25*period) }
        guard candidates.count >= 32 else { return nil }
        let probes = stride(from: 0, to: candidates.count, by: max(1,candidates.count/64)).map { candidates[$0] }
        let groups = Dictionary(grouping: candidates) { min(11,max(0, Int(12*($0.time-firstKick)/span))) }
        let edgeSpan = Double(16*grid.beatsPerBar)*period
        let front = candidates.filter { $0.time <= firstKick+edgeSpan }
        let back = candidates.filter { $0.time >= lastKick-edgeSpan }
        func sampleEdge(_ values: [Landmark]) -> [Landmark] {
            stride(from: 0, to: values.count, by: max(1,(values.count+19)/20)).map { values[$0] }
        }
        let frontProbes = sampleEdge(front), backProbes = sampleEdge(back)
        var winner: (template: [Float], norm: Double, count: Int, score: Int)?
        // Choose a repeated sound by waveform similarity, before computing any drift.
        for index in groups.keys.sorted() {
            let strongest = groups[index]!.sorted { $0.strength > $1.strength }
            for reference in strongest.prefix(2) {
                let template = Array(reference.waveform[padding..<padding+length])
                let norm = template.reduce(0.0) { $0+Double($1*$1) }
                let matches = probes.filter { shift(template,norm,$0) != nil }.count
                guard matches >= max(6,probes.count/6) else { continue }
                // Prefer the drum voice that recurs at both ends. No timing residual
                // is inspected in template selection.
                let frontMatches = frontProbes.filter { shift(template,norm,$0) != nil }.count
                let backMatches = backProbes.filter { shift(template,norm,$0) != nil }.count
                let score = matches + 3*min(frontMatches,backMatches)
                if score > (winner?.score ?? 0) { winner = (template,norm,matches,score) }
            }
        }
        guard let winner, winner.count >= max(6,probes.count/6) else { return nil }
        var pairs: [(beat: Int,time: Double)] = []
        for candidate in candidates {
            guard let offset = shift(winner.template,winner.norm,candidate) else { continue }
            let time = candidate.time+offset
            pairs.append((Int(((time-grid.firstBeat)/period).rounded()), time))
        }
        guard pairs.count >= 32 else { return nil }
        let original = Evidence(grid: grid, times: pairs.map(\.time))
        guard allowRefinement, !grid.isLocked else { return original }
        // Reserve the entire opening (including a delayed phrase) and final
        // 16 bars. A fixed position in the bar avoids swing bias. When that
        // position is sparse, split by drum occurrence instead of beat number.
        let firstTraining = firstKick + Double(grid.beatsPerBar*(16+grid.barsPerPhrase+1))*period
        let lastTraining = lastKick - Double(grid.beatsPerBar*16)*period
        let reference = pairs.filter { $0.time > firstTraining && $0.time < lastTraining
            && $0.beat.isMultiple(of: grid.beatsPerBar) }
        let fixedPosition = !periodOnly && hasSpan(reference, span: span)
        var train: [Match] = []
        var check: [Match] = []
        var interior = 0
        for pair in pairs {
            if pair.time > firstTraining && pair.time < lastTraining {
                let use = fixedPosition ? pair.beat.isMultiple(of: grid.beatsPerBar) : interior.isMultiple(of: 2)
                interior += 1
                if use { train.append(pair); continue }
            }
            check.append(pair)
        }
        guard let fitted = fittedPeriod(train, span: span),
              abs(fitted/period - 1)*span <= 0.040,
              let validation = fittedPeriod(check, span: span),
              abs(validation/fitted - 1)*span <= 0.001 else { return original }

        // Keep beat numbers fixed. A good interior slope cannot justify a
        // conflicting outro, nor can phase re-anchoring repair a bad slope.
        let origins = train.map { $0.time-Double($0.beat)*fitted }.sorted()
        let anchor = origins[origins.count/2]
        let residuals = check.map { $0.time - (anchor + Double($0.beat)*fitted) }
        let frontErrors = zip(check, residuals).compactMap { $0.time <= firstTraining ? $1 : nil }.sorted()
        let backErrors = zip(check, residuals).compactMap { $0.time >= lastTraining ? $1 : nil }.sorted()
        let bothEnds = min(frontErrors.count, backErrors.count) >= 4
        if bothEnds {
            let change = backErrors[backErrors.count/2] - frontErrors[frontErrors.count/2]
            guard abs(change) <= 0.001 else { return original }
        }

        let narrow = origins[origins.count*9/10]-origins[origins.count/10] <= 0.0015
        var adjusted = grid
        adjusted.bpm = 60/fitted
        if narrow && fixedPosition && abs(anchor-grid.firstBeat) <= 0.035 {
            adjusted.firstBeat = anchor
        } else {
            // Delayed bass oscillations can repeat with a precise period but
            // must never displace the grid onto the body of the drum.
            // A pickup or a syncopated last kick is fine. If neither end
            // supports this beat phase, the pattern could be a subdivision.
            guard bothEnds, abs(fitted/period - 1)*span > 0.001,
                  adjusted.isOnBeat(firstKick, tolerance: 0.035) || adjusted.isOnBeat(lastKick, tolerance: 0.035),
                  supportsClock(origins), supportsClock(residuals) else { return original }
            if !periodOnly && narrow && abs(anchor-grid.firstBeat) <= 0.005 { adjusted.firstBeat = anchor }
        }
        return Evidence(grid: adjusted, times: check.map(\.time))
    }

    private typealias Match = (beat: Int, time: Double)

    /// A bass cycle can produce several distinct correlation delays. Require
    /// tight clusters in both sets before using such a sound for period alone.
    private static func supportsClock(_ offsets: [Double]) -> Bool {
        var remaining = offsets.sorted()
        var centers = [Double]()
        for _ in 0..<3 {
            var left = 0
            var best = 0..<0
            for right in remaining.indices {
                while remaining[right] - remaining[left] > 0.002 { left += 1 }
                if right-left+1 > best.count { best = left..<(right+1) }
            }
            guard best.count >= 8 else { return false }
            // Do not subdivide one broad, noisy rise into adjacent bands.
            let center = remaining[best.lowerBound + best.count / 2]
            guard centers.allSatisfy({ abs($0-center) >= 0.005 }) else { return false }
            centers.append(center)
            remaining.removeSubrange(best)
            if remaining.count * 5 <= offsets.count { return true }
        }
        return false
    }

    private static func hasSpan(_ points: [Match], span: Double) -> Bool {
        guard points.count >= 16, let a = points.first, let b = points.last else { return false }
        return b.time-a.time >= 0.32*span
    }

    /// Median long-baseline period, bounded in work even for extended recordings.
    private static func fittedPeriod(_ points: [Match], span: Double) -> Double? {
        guard hasSpan(points, span: span), let a = points.first, let b = points.last else { return nil }
        let step = max(1, (points.count+63)/64)
        let anchors = stride(from: 0, to: points.count, by: step).map { points[$0] }
        var periods = [Double]()
        for i in anchors.indices {
            for other in anchors[(i+1)...] where other.time-anchors[i].time > 0.35*(b.time-a.time)
                && other.beat > anchors[i].beat {
                periods.append((other.time-anchors[i].time)/Double(other.beat-anchors[i].beat))
            }
        }
        guard periods.count >= 8 else { return nil }
        periods.sort()
        return periods[periods.count/2]
    }
}
