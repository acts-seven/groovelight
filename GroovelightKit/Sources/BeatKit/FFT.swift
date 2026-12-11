import Foundation

/// Small in-place radix-2 FFT, shared by the key and tempo analyzers (both are pure math, no audio frameworks).
enum FFT {
    /// Input length must be a power of two. Output is in the same arrays, bit-reversed order fixed in place.
    static func transform(real: inout [Double], imag: inout [Double]) {
        let n = real.count
        guard n >= 2, n & (n - 1) == 0 else { return }

        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while j & bit != 0 {
                j ^= bit
                bit >>= 1
            }
            j ^= bit
            if i < j {
                real.swapAt(i, j)
                imag.swapAt(i, j)
            }
        }

        var length = 2
        while length <= n {
            let angle = -2 * Double.pi / Double(length)
            let stepReal = cos(angle), stepImag = sin(angle)
            for start in stride(from: 0, to: n, by: length) {
                var wReal = 1.0, wImag = 0.0
                for k in 0..<(length / 2) {
                    let evenReal = real[start + k], evenImag = imag[start + k]
                    let odd = start + k + length / 2
                    let oddReal = real[odd] * wReal - imag[odd] * wImag
                    let oddImag = real[odd] * wImag + imag[odd] * wReal
                    real[start + k] = evenReal + oddReal
                    imag[start + k] = evenImag + oddImag
                    real[odd] = evenReal - oddReal
                    imag[odd] = evenImag - oddImag
                    let next = wReal * stepReal - wImag * stepImag
                    wImag = wReal * stepImag + wImag * stepReal
                    wReal = next
                }
            }
            length *= 2
        }
    }
}
