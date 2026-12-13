import Foundation

/// Finds a song's tempo and beat phase from its samples.
///
/// The onset envelope is spectral flux (a 256-sample FFT every 64 samples at ~11 kHz): rises in the spectrum
/// mark hits, while held notes and decays do not. Tempo is scored by autocorrelation times the Fourier magnitude
/// at the exact candidate rate (which rules out the common 1.5x error), then confirmed against the tempo's simple
/// ratios so a triplet or shuffle peak cannot win over the real beat. A broad prior near 132 BPM breaks ties between similar candidates.
/// TrackPulse tests the local tempo against other sections and independent kick timings.
public enum TempoEstimator {
    public struct Options: Sendable {
        public var minBPM = 60.0
        public var maxBPM = 200.0
        /// Kept for callers that set it: candidates are now re-scored against `minBPM...maxBPM` instead of
        /// being folded into this range.
        public var preferredRange = 70.0...180.0
        /// Window and hop in samples of the decimated (~11 kHz) signal.
        public var frameSize = 256
        public var hopSize = 64
        public init() {}
    }

    /// The tempo ratios re-scored once the strongest lag is known: half, three-quarters, one, four thirds,
    /// three halves and double time. The thirds are what let a triplet or shuffle peak be left for the beat.
    static let confirmationRatios = [0.5, 0.75, 1.0, 4.0 / 3.0, 1.5, 2.0]

    /// The best confirmable tempo around `measuredTempo`: every ratio is re-scored at its implied lag and the
    /// strongest one inside `minBPM...maxBPM` wins. `nil` when none is measurable or playable.
    static func confirmedTempo(measuredTempo: Double, bestLag: Double, minBPM: Double, maxBPM: Double,
                               maxLag: Int, score: (Int) -> Double) -> (tempo: Double, lag: Double, score: Double)? {
        var best: (tempo: Double, lag: Double, score: Double)?
        for factor in confirmationRatios {
            let tempo = measuredTempo * factor
            let lag = bestLag / factor
            guard tempo >= minBPM, tempo <= maxBPM, lag >= 2, lag <= Double(maxLag) else { continue }
            let value = score(Int(lag.rounded()))
            if value > (best?.score ?? -Double.infinity) { best = (tempo, lag, value) }
        }
        return best
    }

    public static func estimate(samples: [Float], sampleRate: Double, options: Options = Options()) -> BeatGrid? {
        guard sampleRate.isFinite, sampleRate > 0, options.frameSize >= 64,
              options.frameSize.nonzeroBitCount == 1, options.hopSize > 0,
              options.minBPM.isFinite, options.maxBPM.isFinite, options.minBPM > 0,
              options.maxBPM >= options.minBPM,
              samples.count > options.frameSize else { return nil }

        let decimation = max(1, Int(sampleRate / 11_025))
        let rate = sampleRate / Double(decimation)
        let total = samples.count / decimation
        let size = min(options.frameSize, 1_024)
        let hop = min(max(1, options.hopSize), size / 2)
        let frames = (total - size) / hop + 1
        guard frames >= 32 else { return nil }

        var mono = [Double](repeating: 0, count: total)
        for i in 0..<total {
            var sum = 0.0
            for j in 0..<decimation { sum += Double(samples[i * decimation + j]) }
            mono[i] = sum / Double(decimation)
        }

        // 1. Spectral flux: how much each frequency bin rose since the previous frame.
        var onset = [Double](repeating: 0, count: frames)
        var previous = [Double](repeating: 0, count: size / 2)
        var real = [Double](repeating: 0, count: size)
        var imag = [Double](repeating: 0, count: size)
        let hann = (0..<size).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(size - 1)) }
        let fft = FFT.plan(size: size)
        for frame in 0..<frames {
            for i in 0..<size {
                real[i] = mono[frame * hop + i] * hann[i]
                imag[i] = 0
            }
            fft.apply(real: &real, imag: &imag)
            var flux = 0.0
            for bin in 1..<(size / 2) {
                let magnitude = (real[bin] * real[bin] + imag[bin] * imag[bin]).squareRoot()
                let rise = magnitude - previous[bin]
                if rise > 0 { flux += rise }
                previous[bin] = magnitude
            }
            onset[frame] = flux
        }

        // Remove the local floor so a continuously loud track does not look like a series of beats.
        var flattened = [Double](repeating: 0, count: frames)
        for i in 0..<frames {
            let from = max(0, i - 12), to = min(frames - 1, i + 12)
            var sum = 0.0
            for j in from...to { sum += onset[j] }
            flattened[i] = max(0, onset[i] - sum / Double(to - from + 1))
        }
        guard let peak = flattened.max(), peak > 0 else { return nil }
        onset = flattened.map { $0 / peak }
        var smoothed = onset
        for i in 1..<(frames - 1) { smoothed[i] = (onset[i - 1] + 2 * onset[i] + onset[i + 1]) / 4 }
        onset = smoothed
        let mean = onset.reduce(0, +) / Double(frames)
        let centered = onset.map { $0 - mean }

        // 2. Autocorrelation and Fourier magnitude at every candidate lag.
        let framesPerSecond = rate / Double(hop)
        let lagMin = max(2, Int((60 * framesPerSecond / options.maxBPM).rounded()))
        let lagMax = max(lagMin + 2, Int((60 * framesPerSecond / options.minBPM).rounded()))
        let maxLag = min(frames - 2, lagMax * 2 + 2)
        guard maxLag > lagMin else { return nil }
        var autocorrelation = [Double](repeating: 0, count: maxLag + 1)
        for lag in 1...maxLag {
            var sum = 0.0
            for i in 0..<(frames - lag) { sum += centered[i] * centered[i + lag] }
            autocorrelation[lag] = sum / Double(frames - lag)
        }
        func fourier(_ lag: Int) -> Double {
            guard lag >= 2 else { return 0 }
            let angle = 2 * Double.pi / Double(lag)
            let stepReal = cos(angle), stepImag = sin(angle)
            var waveReal = 1.0, waveImag = 0.0
            var realPart = 0.0, imagPart = 0.0
            for i in 0..<frames {
                realPart += centered[i] * waveReal
                imagPart += centered[i] * waveImag
                let next = waveReal * stepReal - waveImag * stepImag
                waveImag = waveReal * stepImag + waveImag * stepReal
                waveReal = next
            }
            return (realPart * realPart + imagPart * imagPart).squareRoot() / Double(frames)
        }

        func bpm(forLag lag: Double) -> Double { 60 * framesPerSecond / lag }

        // The evidence at a lag, before the tempo prior: autocorrelation weighted by the exact-rate Fourier
        // magnitude (which rejects half/double-and-a-half tempo mistakes), reinforced by the second harmonic
        // and the half lag.
        func evidence(lag: Int) -> Double {
            guard lag >= 2, lag <= maxLag else { return 0 }
            var score = max(0, autocorrelation[lag]) * (0.25 + fourier(lag).squareRoot())
            if lag * 2 <= maxLag { score += 0.35 * max(0, autocorrelation[lag * 2]) }
            score += 0.25 * max(0, autocorrelation[max(2, lag / 2)])
            return score
        }

        // Short audio cannot hold the slowest tempo's lag: never search past what was measured.
        let searchMaxLag = min(lagMax, maxLag)
        guard searchMaxLag > lagMin else { return nil }
        var scores = [Double](repeating: 0, count: maxLag + 1)
        var rawScores = [Double](repeating: 0, count: maxLag + 1)
        var evidencePeak = 0.0
        for lag in lagMin...searchMaxLag {
            rawScores[lag] = evidence(lag: lag)
            evidencePeak = max(evidencePeak, rawScores[lag])
        }
        guard evidencePeak > 0 else { return nil }

        // Use the dance-tempo prior to break ties among strong candidates. Cross-section kick
        // timing in TrackPulse checks the alternative metrical levels across the complete track.
        func score(lag: Int) -> Double {
            let raw = (lag >= lagMin && lag <= searchMaxLag) ? rawScores[lag] : evidence(lag: lag)
            guard raw > 0 else { return 0 }
            let prior = exp(-0.5 * pow(log(bpm(forLag: Double(lag)) / 132) / 0.8, 2))
            let normalized = min(1, raw / evidencePeak)
            return raw * (1 - normalized * (1 - prior))
        }

        var bestLag = Double(lagMin)
        var bestScore = -Double.infinity
        for lag in lagMin...searchMaxLag {
            let value = score(lag: lag)
            scores[lag] = value
            if value > bestScore { bestScore = value; bestLag = Double(lag) }
        }
        guard bestScore > 0 else { return nil }

        // Sub-frame accuracy: fit a parabola through the peak and its neighbours.
        let peakLag = Int(bestLag)
        if peakLag > 1, peakLag < maxLag {
            let a = scores[peakLag - 1], b = scores[peakLag], c = scores[peakLag + 1]
            let denominator = a - 2 * b + c
            if abs(denominator) > 1e-12 { bestLag += 0.5 * (a - c) / denominator }
        }

        // Confirm the octave: the strongest lag can sit on a triplet or shuffle subdivision (four thirds or three
        // quarters of the beat), which folding by powers of two can never fix. Re-score the tempo's simple ratios
        // at their implied periods and keep the best one that is playable.
        guard let confirmed = confirmedTempo(measuredTempo: bpm(forLag: bestLag), bestLag: bestLag,
                                            minBPM: options.minBPM, maxBPM: options.maxBPM, maxLag: maxLag,
                                            score: score) else { return nil }
        let chosenScore = confirmed.score
        let lag = confirmed.lag
        let tempo = confirmed.tempo
        guard tempo >= options.minBPM, tempo <= options.maxBPM, lag > 1 else { return nil }

        // 3. Beat phase: slide a comb of the tempo's period over the onsets and keep the best fit.
        // Quarter-frame steps with interpolation keep the phase accurate even with a coarse hop.
        func combScore(_ phase: Double) -> Double {
            var score = 0.0
            var index = phase
            while index < Double(frames - 1) {
                let whole = Int(index)
                let fraction = index - Double(whole)
                score += onset[whole] * (1 - fraction) + onset[whole + 1] * fraction
                index += lag
            }
            return score
        }
        let periodSteps = max(4, Int(lag.rounded()) * 4)
        var bestQuarter = 0
        var bestPhaseScore = -Double.infinity
        for offset in 0..<periodSteps {
            let score = combScore(Double(offset) / 4)
            if score > bestPhaseScore { bestPhaseScore = score; bestQuarter = offset }
        }

        let sorted = scores[lagMin...searchMaxLag].sorted()
        let median = sorted[sorted.count / 2]
        let confidence = max(0, min(1, (chosenScore - median) / (abs(chosenScore) + 1e-9)))
        // A hit is strongest when it sits at the centre of the FFT window, so the frame index is early
        // by half a window; put the beat back at the hit's actual time.
        let timestampOffset = Double(size) / (2 * rate)
        return BeatGrid(bpm: (tempo * 100).rounded() / 100,
                        firstBeat: Double(bestQuarter) / 4 / framesPerSecond + timestampOffset,
                        confidence: (confidence * 100).rounded() / 100)
    }
}
