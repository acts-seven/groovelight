import Foundation

/// Finds a song's key from its audio. The front end follows the same shape as rekordbox's key analysis
/// (as reverse-engineered by rbxport): FFT peaks, spectral whitening, a harmonic pitch-class profile,
/// a per-frame gate, then correlation against EDM-fitted major/minor profiles and a minor tie-break.
///
/// Pure math, no audio frameworks: callers downmix and hand over mono float samples.
public enum KeyDetector {
    /// How much audio (seconds) is enough to decide a key.
    public static let analysisSeconds = 30.0

    /// Faraldo's edma profiles, fitted on electronic dance music (research: rbxport key.md).
    /// Index 0 is the tonic; the other entries are the 12 pitch classes in ascending semitones.
    private static let majorProfile = [1.00, 0.29, 0.50, 0.40, 0.60, 0.56, 0.32, 0.80, 0.31, 0.45, 0.42, 0.39]
    private static let minorProfile = [1.00, 0.31, 0.44, 0.58, 0.33, 0.49, 0.29, 0.78, 0.43, 0.29, 0.53, 0.32]

    public static func detect(samples: [Float], sampleRate: Double, seconds: Double = analysisSeconds) -> KeyEstimate? {
        let decimation = max(1, Int(sampleRate / 11_025))
        let rate = sampleRate / Double(decimation)
        let available = samples.count / decimation
        let total = min(available, max(0, Int(seconds * rate)))
        guard total > 4_096 else { return nil }

        // Downsample by averaging: a cheap low-pass before the FFT, which also reduces aliasing.
        var mono = [Double](repeating: 0, count: total)
        for i in 0..<total {
            var sum = 0.0
            for j in 0..<decimation { sum += Double(samples[i * decimation + j]) }
            mono[i] = sum / Double(decimation)
        }

        let size = 2_048 // ~186 ms at 11 kHz: fine pitch resolution for a chord-based key
        let hop = 1_024
        var chroma = [Double](repeating: 0, count: 12)
        var envelope = [Double](repeating: 0, count: 12)
        var usedFrames = 0
        var real = [Double](repeating: 0, count: size)
        var imag = [Double](repeating: 0, count: size)
        var magnitudes = [Double](repeating: 0, count: size / 2)

        var frame = 0
        while frame + size <= total {
            var energy = 0.0
            for i in 0..<size {
                let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(size - 1))
                real[i] = mono[frame + i] * window
                imag[i] = 0
                energy += mono[frame + i] * mono[frame + i]
            }
            if energy > 1e-6 {
                FFT.transform(real: &real, imag: &imag)
                var frameMax = 0.0
                for bin in 1..<(size / 2) {
                    let m = (real[bin] * real[bin] + imag[bin] * imag[bin]).squareRoot()
                    magnitudes[bin] = m
                    if m > frameMax { frameMax = m }
                }
                // Gate: only peaks that matter in this frame. Held noise and the floor do not vote.
                let floor = frameMax * 0.2
                if floor > 0 {
                    for bin in 1..<(size / 2) {
                        let m = magnitudes[bin]
                        guard m >= floor else { continue }
                        let frequency = Double(bin) * rate / Double(size)
                        guard frequency >= 65, frequency <= 2_500 else { continue }
                        let midi = 69 + 12 * log2(frequency / 440)
                        let nearest = midi.rounded()
                        guard abs(midi - nearest) < 0.45 else { continue }
                        let note = Int(nearest)
                        chroma[Self.pitch(note)] += m
                        envelope[Self.pitch(note)] += m
                        // A note's harmonics (f/2, f/3, f/4) vote for its own pitch class.
                        chroma[Self.pitch(note - 12)] += m * 0.6
                        chroma[Self.pitch(note - 19)] += m * 0.36
                        chroma[Self.pitch(note - 24)] += m * 0.22
                    }
                    usedFrames += 1
                }
            }
            frame += hop
        }
        guard usedFrames >= 3 else { return nil }

        // Whitening: a pitch class that is always loud should not drown one that is only sometimes present.
        let meanEnvelope = envelope.reduce(0, +) / 12
        if meanEnvelope > 0 {
            for i in 0..<12 {
                chroma[i] /= (0.2 + envelope[i] / meanEnvelope).squareRoot()
            }
        }
        let peak = chroma.max() ?? 0
        guard peak > 0 else { return nil }
        chroma = chroma.map { $0 / peak }

        // Correlate against all 24 rotations of both profiles.
        var majorScores = [Double](repeating: -Double.infinity, count: 12)
        var minorScores = [Double](repeating: -Double.infinity, count: 12)
        var best = -Double.infinity
        var bestTonic = 0
        var bestMinor = false
        for isMinor in [false, true] {
            let profile = isMinor ? Self.minorProfile : Self.majorProfile
            for tonic in 0..<12 {
                let rotated = (0..<12).map { profile[($0 - tonic + 12) % 12] }
                let score = Self.correlation(chroma, rotated)
                if isMinor { minorScores[tonic] = score } else { majorScores[tonic] = score }
                if score > best {
                    best = score
                    bestTonic = tonic
                    bestMinor = isMinor
                }
            }
        }
        guard best > 0.35, best.isFinite else { return nil }

        // A major and its parallel minor are often a toss-up; dance music leans minor (rekordbox does this too).
        if !bestMinor, let major = majorScores.indices.max(by: { majorScores[$0] < majorScores[$1] }) {
            let minor = minorScores[major]
            if minor.isFinite, majorScores[major] - minor <= 0.1 {
                bestTonic = major
                bestMinor = true
            }
        }

        let alternative = (0..<12).flatMap { [majorScores[$0], minorScores[$0]] }
            .filter { $0.isFinite && $0 < best }.max() ?? best
        let margin = max(0, best - alternative)
        return KeyEstimate(key: MusicalKey(tonic: bestTonic, isMinor: bestMinor),
                           confidence: min(1, max(0, (best * 0.8 + margin * 2))))
    }

    private static func pitch(_ midi: Int) -> Int { ((midi % 12) + 12) % 12 }

    /// Pearson correlation ignores overall loudness and compares the shape of the two vectors.
    private static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let meanA = a.reduce(0, +) / Double(a.count)
        let meanB = b.reduce(0, +) / Double(b.count)
        var numerator = 0.0, sumA = 0.0, sumB = 0.0
        for i in 0..<a.count {
            let da = a[i] - meanA, db = b[i] - meanB
            numerator += da * db
            sumA += da * da
            sumB += db * db
        }
        let denominator = (sumA * sumB).squareRoot()
        return denominator > 0 ? numerator / denominator : 0
    }
}
