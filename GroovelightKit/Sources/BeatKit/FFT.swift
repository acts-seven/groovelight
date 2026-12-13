import Foundation

/// Immutable in-place radix-2 FFT plan shared across frames and analysis workers.
struct FFT: Sendable {
    private static let tempo = FFT(size: 256)
    private static let key = FFT(size: 2_048)
    private let size: Int
    private let swaps: [(Int, Int)]
    private let pairs: [(SIMD2<Double>, SIMD2<Double>)]

    static func plan(size: Int) -> FFT {
        switch size {
        case 256: return tempo
        case 2_048: return key
        default: return FFT(size: size)
        }
    }

    private init(size n: Int) {
        precondition(n >= 2 && n.nonzeroBitCount == 1)
        size = n
        var swaps: [(Int, Int)] = []
        swaps.reserveCapacity(n / 2)
        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while j & bit != 0 {
                j ^= bit
                bit >>= 1
            }
            j ^= bit
            if i < j { swaps.append((i, j)) }
        }
        self.swaps = swaps

        // Keep the original recurrence and operation order for identical floating-point results.
        // Each stage has half as many coefficients as its length, beginning at index length/2 - 1.
        var twiddles: [(Double, Double)] = []
        twiddles.reserveCapacity(n - 1)
        var length = 2
        while length <= n {
            let angle = -2 * Double.pi / Double(length)
            let stepReal = cos(angle), stepImag = sin(angle)
            var wReal = 1.0, wImag = 0.0
            for _ in 0..<(length / 2) {
                twiddles.append((wReal, wImag))
                let next = wReal * stepReal - wImag * stepImag
                wImag = wReal * stepImag + wImag * stepReal
                wReal = next
            }
            length *= 2
        }
        // The first stage uses unity. Later stage boundaries fall on pairs.
        pairs = stride(from: 1, to: twiddles.count, by: 2).map { k in
            let (a, b) = twiddles[k], (c, d) = twiddles[k + 1]
            return (SIMD2(a, c), SIMD2(b, d))
        }
    }

    static func transform(real: inout [Double], imag: inout [Double]) {
        guard real.count >= 2, real.count.nonzeroBitCount == 1 else { return }
        plan(size: real.count).apply(real: &real, imag: &imag)
    }

    func apply(real: inout [Double], imag: inout [Double]) {
        precondition(real.count == size && imag.count == size)
        real.withUnsafeMutableBufferPointer { re in
            imag.withUnsafeMutableBufferPointer { im in
                for (i, j) in swaps {
                    re.swapAt(i, j)
                    im.swapAt(i, j)
                }
                // Each lane handles a separate butterfly, keeping the scalar arithmetic order.
                // Both buffers have exactly size elements. Each span contains two equal halves,
                // and a pair fits because all halves after the unity stage are even.
                let r = re.baseAddress!, i = im.baseAddress!
                for j in stride(from: 0, to: size, by: 2) {
                    let x = r[j], y = i[j]
                    r[j] = x + r[j + 1]
                    i[j] = y + i[j + 1]
                    r[j + 1] = x - r[j + 1]
                    i[j + 1] = y - i[j + 1]
                }
                var half = 2
                while half < size {
                    for start in stride(from: 0, to: size, by: half * 2) {
                        for k in stride(from: 0, to: half, by: 2) {
                            let even = start + k, odd = even + half
                            let (wr, wi) = pairs[(half + k) / 2 - 1]
                            let ar = SIMD2(r[even], r[even + 1]), ai = SIMD2(i[even], i[even + 1])
                            let br = SIMD2(r[odd], r[odd + 1]), bi = SIMD2(i[odd], i[odd + 1])
                            let tr = br * wr - bi * wi
                            let ti = br * wi + bi * wr
                            let er = ar + tr, ei = ai + ti
                            let or = ar - tr, oi = ai - ti
                            (r[even], r[even + 1]) = (er.x, er.y)
                            (i[even], i[even + 1]) = (ei.x, ei.y)
                            (r[odd], r[odd + 1]) = (or.x, or.y)
                            (i[odd], i[odd + 1]) = (oi.x, oi.y)
                        }
                    }
                    half *= 2
                }
            }
        }
    }
}
