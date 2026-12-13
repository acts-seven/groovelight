import Foundation

/// Reject pitched notes and percussion that has a sharp attack but no kick-like body.
/// These measurements are relative to the observed attack and never consult a beat grid.
enum KickTimbre {
    static func hasDrumBody(samples: [Float], rate: Double, onset: Double) -> Bool {
        let start = max(0, Int(onset * rate))
        let end = min(samples.count, start + Int(0.122 * rate))
        guard end - start >= Int(0.035 * rate) else { return false }
        let stride = max(1, Int(rate / 3_000))
        let step = Double(stride) / rate
        let alpha = 1 - exp(-2 * Double.pi * 180 * step)
        var stage = 0.0, low = 0.0
        var body: [Double] = []
        var fullPower = 0.0, lowPower = 0.0
        var i = max(0, start - 12 * stride)
        while i + stride <= end {
            var sum = 0.0, power = 0.0
            for j in i..<(i + stride) {
                let x = Double(samples[j])
                sum += x
                power += x * x
            }
            stage += alpha * (sum / Double(stride) - stage)
            low += alpha * (stage - low)
            if i >= start {
                body.append(low)
                let t = Double(body.count) * step
                if t >= 0.012 && t <= 0.085 {
                    lowPower += low * low
                    fullPower += power / Double(stride)
                }
            }
            i += stride
        }
        guard lowPower > 0.09 * fullPower, let peak = body.lazy.map(abs).max(), peak >= 0.001 else { return false }

        // Hysteresis keeps high-frequency ripple on one half-cycle from adding cycles.
        let level = 0.07 * peak
        var cycles: [(time: Double, hz: Double)] = []
        var previous: Double?, negative = false
        for j in 1..<body.count {
            if body[j] < -level { negative = true }
            if negative && body[j] >= level {
                var zero = j
                while zero > 0 && body[zero - 1] >= 0 { zero -= 1 }
                var crossing = Double(zero) * step
                if zero > 0 {
                    crossing -= step * body[zero] / max(1e-12, body[zero] - body[zero-1])
                }
                if let previous, crossing > previous {
                    cycles.append(((previous + crossing) * 0.5, 1 / (crossing - previous)))
                }
                previous = crossing
                negative = false
            }
        }
        let settled = cycles.filter { $0.time >= 0.028 }
        guard let fundamental = median(settled.map(\.hz)), fundamental <= 148 else {
            // A very short, deep kick can finish before two full cycles are measurable.
            return cycles.count <= 2 && lowPower > 0.32 * fullPower
        }
        // A bass guitar often has a noisy pick followed by a steady note. Its first
        // zero crossings alone can look like the sweep of an electronic kick.
        if fundamental >= 90, let late = median(settled.filter { $0.time >= 0.060 }.map(\.hz)),
           late >= 100 {
            let middle = settled.filter { $0.time < 0.060 }.map(\.hz)
            if let mid = median(middle), abs(mid - late) < 0.13 * late { return false }
        }
        let regular = cycles.filter { $0.time >= 0.012 && $0.time <= 0.105 }.map(\.hz)
        if regular.count >= 3, let centre = median(regular),
           regular.allSatisfy({ abs($0 - centre) <= 0.040 * centre }) {
            let attackEnd = min(body.count, Int(0.040 / step))
            let tailStart = min(body.count, Int(0.075 / step))
            let attackPeak = body.prefix(attackEnd).lazy.map(abs).max() ?? 0
            let tailPeak = body.dropFirst(tailStart).lazy.map(abs).max() ?? 0
            if tailPeak >= 0.74 * attackPeak { return false }
        }
        let early = cycles.prefix(3).map(\.hz)
        let fallingPitch = early.max().map { $0 >= fundamental * 1.19 } ?? false
        if fallingPitch { return true }
        // A kick can have a fixed pitch. A decaying percussive body distinguishes this
        // case from a level, sustained bass note ringing underneath a hat or clap.
        func rms(from: Double, to: Double) -> Double? {
            let lo = Int(from / step), hi = min(body.count, Int(to / step))
            guard hi > lo else { return nil }
            return sqrt(body[lo..<hi].reduce(0) { $0 + $1 * $1 } / Double(hi - lo))
        }
        guard let attack = rms(from: 0.006, to: 0.042), let tail = rms(from: 0.075, to: 0.115) else { return false }
        return tail <= attack * 0.72
    }

    private static func median(_ values: [Double]) -> Double? {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return nil }
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }
}

/// Compares two early percussion waveforms directly. Both bands must agree at the
/// same lag, including the rising edge in the higher band and the subsequent bass
/// body. A matching pitch or repeated inter-onset interval supplies no evidence.
struct CueRecurrence {
    private static let rate = 3_000.0
    private static let leading = 150
    let low: [Double]
    let high: [Double]

    init?(samples: [Float], rate: Double, time: Double) {
        guard rate.isFinite, rate >= Self.rate else { return nil }
        let center = Int((time*rate).rounded())
        let n = 500
        let step = rate/Self.rate
        guard center >= 0, Double(center) + Double(n-Self.leading)*step <= Double(samples.count) else { return nil }
        var sub = 0.0, bass = 0.0, treble = 0.0
        let a35 = 1-exp(-2*Double.pi*35/Self.rate), a150 = 1-exp(-2*Double.pi*150/Self.rate)
        let a90 = 1-exp(-2*Double.pi*90/Self.rate), a1000 = 1-exp(-2*Double.pi*1000/Self.rate)
        var removeLow = 0.0, low = [Double](), high = [Double]()
        low.reserveCapacity(n)
        high.reserveCapacity(n)
        for i in 0..<n {
            let begin = center + Int(floor(Double(i-Self.leading)*step))
            let end = center + Int(floor(Double(i+1-Self.leading)*step))
            var mean = 0.0
            if end > 0 {
                for j in max(0,begin)..<end { mean += Double(samples[j]) }
                mean /= Double(end-begin)
            }
            sub += a35*(mean-sub)
            bass += a150*(mean-sub-bass)
            removeLow += a90*(mean-removeLow)
            treble += a1000*(mean-removeLow-treble)
            low.append(bass)
            high.append(treble)
        }
        self.low = low
        self.high = high
    }

    func matches(_ reference: Self) -> Bool {
        func correlation(_ a: [Double], _ b: [Double], _ range: Range<Int>, _ shift: Int) -> Double {
            var dot = 0.0, aa = 0.0, bb = 0.0
            for i in range {
                let u = a[i], v = b[i+shift]
                dot += u*v
                aa += u*u
                bb += v*v
            }
            guard min(aa,bb) > Double(range.count)*1e-6 else { return 0 }
            return dot/sqrt(aa*bb)
        }
        let attack = (Self.leading-12)..<(Self.leading+88)
        let body = (Self.leading+15)..<(Self.leading+235)
        for shift in -96...96 {
            if correlation(high,reference.high,attack,shift) >= 0.94 &&
               correlation(low,reference.low,body,shift) >= 0.975 { return true }
        }
        return false
    }
}
