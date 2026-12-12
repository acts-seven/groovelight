import Accelerate
import AVFAudio
import Foundation
import os

/// One snapshot of the audio being played, ready for visualizers.
public struct SpectrumFrame: Sendable {
    /// Log-spaced band magnitudes in 0...1, low to high frequency.
    public var bands: [Float]
    /// Mono waveform samples in -1...1.
    public var waveform: [Float]
    public var bass: Float
    public var mid: Float
    public var treble: Float
    /// Overall loudness in 0...1.
    public var level: Float
    /// True on the frame where an onset (beat) was detected.
    public var isBeat: Bool
    /// Increments on every detected beat, so readers polling at a different rate never miss one.
    public var beatCount: Int
    /// Each channel's RMS (linear, 0...1, full scale 1) over the last buffer, for level meters. A mono song has the
    /// same level in both.
    public var leftLevel: Float = 0
    public var rightLevel: Float = 0

    public static let bandCount = 64
    public static let waveformCount = 512

    public static let silent = SpectrumFrame(bands: Array(repeating: 0, count: bandCount),
                                             waveform: Array(repeating: 0, count: waveformCount),
                                             bass: 0, mid: 0, treble: 0, level: 0, isBeat: false, beatCount: 0)
}

/// Runs an FFT over audio buffers coming from an engine tap and publishes the latest `SpectrumFrame`.
///
/// `process(_:)` runs on the audio tap thread, so it allocates nothing and takes no blocking lock: every buffer it
/// needs is pre-allocated, and the published state sits behind an unfair lock (which hands the writer's priority to
/// whoever holds it). `latestFrame` can be read from any thread (the render loop).
public final class SpectrumAnalyzer: Sendable {
    public static let fftSize = 1024

    /// What readers see. The audio thread writes into these buffers in place; readers copy them out
    /// under the lock, so the audio thread never shares (and never copies) an array.
    private struct State {
        var bands = [Float](repeating: 0, count: SpectrumFrame.bandCount)
        var waveform = [Float](repeating: 0, count: SpectrumFrame.waveformCount)
        var previousMagnitudes = [Float](repeating: 0, count: SpectrumAnalyzer.fftSize / 2)
        var fluxHistory = [Float](repeating: 0, count: 43)
        var fluxIndex = 0
        var framesSinceBeat = 0
        var beatCount = 0
        var bass: Float = 0
        var mid: Float = 0
        var treble: Float = 0
        var level: Float = 0
        var isBeat = false
        var leftLevel: Float = 0
        var rightLevel: Float = 0
    }

    /// Buffers the tap thread writes into and reuses every callback.
    /// `process` is only ever called from one audio tap thread (the FFT below makes the same assumption),
    /// so this needs no lock of its own; `@unchecked Sendable` is that promise.
    private final class Scratch: @unchecked Sendable {
        var mono = [Float](repeating: 0, count: SpectrumAnalyzer.fftSize)
        var bands = [Float](repeating: 0, count: SpectrumFrame.bandCount)
        var waveform = [Float](repeating: 0, count: SpectrumFrame.waveformCount)
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let scratch = Scratch()
    private let fft = FFTHolder(size: SpectrumAnalyzer.fftSize)

    public init() {}

    public var latestFrame: SpectrumFrame {
        // Copy out of the lock: handing a reader the state's own arrays would make the audio
        // thread's next write copy them (an allocation on the audio thread).
        state.withLock { state in
            SpectrumFrame(bands: Array(state.bands),
                          waveform: Array(state.waveform),
                          bass: state.bass, mid: state.mid, treble: state.treble,
                          level: state.level, isBeat: state.isBeat, beatCount: state.beatCount,
                          leftLevel: state.leftLevel, rightLevel: state.rightLevel)
        }
    }

    public func reset() {
        // Called off the audio thread (stop, seek), so a fresh value is fine.
        state.withLock { $0 = State() }
    }

    public func process(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let n = SpectrumAnalyzer.fftSize
        let available = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)

        // Mix down to mono, taking the most recent `n` samples (zero padded if the buffer is short).
        let count = min(n, available)
        let offset = available - count
        scratch.mono.withUnsafeMutableBufferPointer { dst in
            let mono = dst.baseAddress!
            // The buffer is reused: start from silence (the source is summed into it).
            vDSP_vclr(mono, 1, vDSP_Length(n))
            for channel in 0..<channelCount {
                vDSP_vadd(mono, 1, channels[channel] + offset, 1, mono, 1, vDSP_Length(count))
            }
            var scale = 1 / Float(max(channelCount, 1))
            vDSP_vsmul(mono, 1, &scale, mono, 1, vDSP_Length(n))
        }
        // Each channel's RMS over the whole buffer, before the mix down.
        var left: Float = 0
        var right: Float = 0
        if channelCount > 0 { vDSP_rmsqv(channels[0], 1, &left, vDSP_Length(available)) }
        if channelCount > 1 { vDSP_rmsqv(channels[1], 1, &right, vDSP_Length(available)) } else { right = left }

        Self.downsample(scratch.mono, into: &scratch.waveform)
        let magnitudes = fft.magnitudes(of: scratch.mono)
        let sampleRate = buffer.format.sampleRate
        Self.logBands(magnitudes, sampleRate: sampleRate, count: SpectrumFrame.bandCount, into: &scratch.bands)
        let leftLevel = left, rightLevel = right

        state.withLock { state in
            // Copy element by element: assigning arrays here would release (and possibly copy)
            // buffers on the audio thread.
            for i in 0..<state.bands.count { state.bands[i] = scratch.bands[i] }
            for i in 0..<state.waveform.count { state.waveform[i] = scratch.waveform[i] }

            // Spectral flux onset detection against a ~1 s moving average.
            var flux: Float = 0
            for i in 0..<min(magnitudes.count, state.previousMagnitudes.count) {
                let diff = magnitudes[i] - state.previousMagnitudes[i]
                if i < 128, diff > 0 { flux += diff }
                state.previousMagnitudes[i] = magnitudes[i]
            }
            let average = state.fluxHistory.reduce(0, +) / Float(state.fluxHistory.count)
            state.fluxHistory[state.fluxIndex] = flux
            state.fluxIndex = (state.fluxIndex + 1) % state.fluxHistory.count
            state.framesSinceBeat += 1
            state.isBeat = flux > average * 1.5 && flux > 0.05 && state.framesSinceBeat > 8
            if state.isBeat {
                state.framesSinceBeat = 0
                state.beatCount += 1
            }

            let third = SpectrumFrame.bandCount / 3
            func mean(_ range: Range<Int>) -> Float {
                var sum: Float = 0
                for i in range { sum += state.bands[i] }
                return range.isEmpty ? 0 : sum / Float(range.count)
            }
            state.bass = mean(0..<third)
            state.mid = mean(third..<(2 * third))
            state.treble = mean((2 * third)..<SpectrumFrame.bandCount)

            var rms: Float = 0
            scratch.mono.withUnsafeBufferPointer { samples in
                vDSP_rmsqv(samples.baseAddress!, 1, &rms, vDSP_Length(n))
            }
            state.level = min(1, rms * 2.5)
            state.leftLevel = leftLevel
            state.rightLevel = rightLevel
        }
    }

    /// Fills `dst` with `samples` strided down to its count (zero padded when there are fewer).
    static func downsample(_ samples: [Float], into dst: inout [Float]) {
        let count = dst.count
        guard samples.count > count else {
            for i in samples.indices { dst[i] = samples[i] }
            for i in samples.count..<count { dst[i] = 0 }
            return
        }
        let step = samples.count / count
        for i in 0..<count { dst[i] = samples[i * step] }
    }

    /// Groups linear FFT bins into log-spaced bands between 30 Hz and 16 kHz, normalized to 0...1.
    static func logBands(_ magnitudes: [Float], sampleRate: Double, count: Int, into bands: inout [Float]) {
        let binWidth = sampleRate / Double(fftSize)
        let lo = log10(30.0), hi = log10(min(16_000, sampleRate / 2))
        for band in 0..<count {
            let f0 = pow(10, lo + (hi - lo) * Double(band) / Double(count))
            let f1 = pow(10, lo + (hi - lo) * Double(band + 1) / Double(count))
            let start = max(1, Int(f0 / binWidth))
            let end = max(start + 1, min(magnitudes.count, Int(ceil(f1 / binWidth))))
            var peak: Float = 0
            for bin in start..<end { peak = max(peak, magnitudes[bin]) }
            // Magnitude to dB, mapped from a -70...0 dB window into 0...1.
            let db = 20 * log10(max(peak, 1e-7))
            bands[band] = min(1, max(0, (db + 70) / 70))
        }
    }
}

/// FFT with a Hann window. Only ever called from the single audio tap thread, hence `@unchecked Sendable`.
private final class FFTHolder: @unchecked Sendable {
    let size: Int
    let window: [Float]
    let dft: vDSP.DiscreteFourierTransform<Float>
    /// Working buffers, reused on every call: allocating them per callback would allocate on the audio thread.
    private var windowed: [Float]
    private let imaginary: [Float]
    private var outputReal: [Float]
    private var outputImaginary: [Float]
    private var magnitudes: [Float]

    init(size: Int) {
        self.size = size
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
        dft = try! vDSP.DiscreteFourierTransform(count: size, direction: .forward, transformType: .complexComplex, ofType: Float.self)
        windowed = [Float](repeating: 0, count: size)
        imaginary = [Float](repeating: 0, count: size)
        outputReal = [Float](repeating: 0, count: size)
        outputImaginary = [Float](repeating: 0, count: size)
        magnitudes = [Float](repeating: 0, count: size / 2)
    }

    /// The magnitudes of `samples`' spectrum. The returned array is reused by the next call:
    /// callers must consume it before processing another buffer (the tap does).
    func magnitudes(of samples: [Float]) -> [Float] {
        vDSP_vmul(samples, 1, window, 1, &windowed, 1, vDSP_Length(size))
        dft.transform(inputReal: windowed, inputImaginary: imaginary,
                      outputReal: &outputReal, outputImaginary: &outputImaginary)
        let half = size / 2
        let norm = 2 / Float(size)
        for i in 0..<half {
            let re = outputReal[i], im = outputImaginary[i]
            magnitudes[i] = sqrt(re * re + im * im) * norm
        }
        return magnitudes
    }
}
