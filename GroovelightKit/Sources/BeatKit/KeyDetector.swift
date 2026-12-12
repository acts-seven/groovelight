import Foundation

/// Finds a song's key from its audio. The front end follows the same shape as rekordbox's key analysis
/// (as reverse-engineered by rbxport): FFT peaks, spectral whitening, a harmonic pitch-class profile,
/// a per-frame gate, then correlation against EDM-fitted major/minor profiles and a minor tie-break.
///
/// Before matching, how far the peaks sit from the semitone grid estimates the track's tuning (a record
/// cut 30 cents sharp, say), and the chroma is compensated for it, as edmkey and rekordbox do. Confidence
/// is keyness (how much of the energy is pitched) times stability (how well the key agrees across
/// overlapping windows), and `detectRegions` uses those windows to find modulations.
///
/// Pure math, no audio frameworks: callers downmix and hand over mono float samples.
public enum KeyDetector {
    /// How much audio (seconds) is enough to decide a key.
    public static let analysisSeconds = 30.0
    /// The weakest correlation with a major/minor profile that is still accepted as a key.
    public static let minimumCorrelation = 0.5
    /// How far the best key must lead the runner-up, or the answer is too ambiguous to trust.
    public static let minimumMargin = 0.05

    /// Faraldo's edma profiles, fitted on electronic dance music (research: rbxport key.md).
    /// Index 0 is the tonic; the other entries are the 12 pitch classes in ascending semitones.
    private static let majorProfile = [1.00, 0.29, 0.50, 0.40, 0.60, 0.56, 0.32, 0.80, 0.31, 0.45, 0.42, 0.39]
    private static let minorProfile = [1.00, 0.31, 0.44, 0.58, 0.33, 0.49, 0.29, 0.78, 0.43, 0.29, 0.53, 0.32]

    /// One stretch of a track that stays in one key, for display and for the mix recommender's awareness.
    public struct KeyRegion: Sendable, Hashable {
        public var key: MusicalKey
        /// Seconds from the start of the analysed audio.
        public var start: TimeInterval
        public var end: TimeInterval
        /// How tonal the region was, 0...1.
        public var confidence: Double

        public init(key: MusicalKey, start: TimeInterval, end: TimeInterval, confidence: Double) {
            self.key = key
            self.start = start
            self.end = end
            self.confidence = confidence
        }
    }

    // MARK: - Public detection

    /// The key of the first `seconds` of audio, or nil when there is not enough pitched material to say.
    public static func detect(samples: [Float], sampleRate: Double, seconds: Double = analysisSeconds) -> KeyEstimate? {
        guard let spectrum = spectrum(samples: samples, sampleRate: sampleRate, seconds: seconds),
              let profile = profile(spectrum, range: 0..<spectrum.frames.count),
              let match = match(profile) else { return nil }
        guard match.score >= minimumCorrelation, match.score - match.runnerUp >= minimumMargin else { return nil }
        let stability = stability(of: match.key, in: spectrum)
        return KeyEstimate(key: match.key,
                           confidence: min(1, max(0, match.keyness * stability)))
    }

    /// Runs the detector across overlapping windows and returns the key regions when the track changes key.
    /// An empty array means one key throughout (or too little audio to tell); the overall key is `detect`'s.
    /// Nothing is stored: the result is for display and for the mix recommender's awareness.
    public static func detectRegions(samples: [Float], sampleRate: Double,
                                     windowSeconds: Double = 8, hopSeconds: Double = 4,
                                     seconds: Double? = nil) -> [KeyRegion] {
        guard let spectrum = spectrum(samples: samples, sampleRate: sampleRate, seconds: seconds) else { return [] }
        let frames = spectrum.frames.count
        let window = max(1, Int(windowSeconds / spectrum.frameSeconds))
        let hop = max(1, Int(hopSeconds / spectrum.frameSeconds))

        var windows: [(key: MusicalKey, start: Int, end: Int, confidence: Double)] = []
        var start = 0
        while true {
            let end = min(frames, start + window)
            if end - start >= 3, let profile = profile(spectrum, range: start..<end), let match = match(profile),
               match.score >= minimumCorrelation, match.score - match.runnerUp >= minimumMargin {
                windows.append((match.key, start, end, match.keyness))
            }
            if end == frames { break }
            start += hop
        }
        guard windows.count >= 2 else { return [] }

        // Majority smoothing: one window that disagrees with both neighbours is a wobble, not a modulation.
        if windows.count >= 3 {
            for i in 1..<(windows.count - 1)
            where windows[i].key != windows[i - 1].key && windows[i - 1].key == windows[i + 1].key {
                windows[i].key = windows[i - 1].key
            }
        }

        var regions: [KeyRegion] = []
        for window in windows {
            let regionStart = Double(window.start) * spectrum.frameSeconds
            let regionEnd = Double(window.end) * spectrum.frameSeconds
            if var last = regions.last, last.key == window.key {
                last.end = regionEnd
                last.confidence = max(last.confidence, window.confidence)
                regions[regions.count - 1] = last
            } else {
                regions.append(KeyRegion(key: window.key, start: regionStart, end: regionEnd,
                                         confidence: window.confidence))
            }
        }
        // Only a track that actually changes key has regions worth showing.
        guard Set(regions.map(\.key)).count > 1 else { return [] }
        return regions
    }

    /// The estimated tuning of the audio in semitones away from concert pitch, in [-0.5, 0.5).
    static func estimateTuning(samples: [Float], sampleRate: Double) -> Double? {
        spectrum(samples: samples, sampleRate: sampleRate, seconds: analysisSeconds)?.tuning
    }

    /// The pieces `detect` combines, before the acceptance threshold: for tests and debugging.
    static func diagnose(samples: [Float], sampleRate: Double) -> (key: MusicalKey, keyness: Double, stability: Double)? {
        guard let spectrum = spectrum(samples: samples, sampleRate: sampleRate, seconds: analysisSeconds),
              let profile = profile(spectrum, range: 0..<spectrum.frames.count),
              let match = match(profile) else { return nil }
        return (match.key, match.keyness, stability(of: match.key, in: spectrum))
    }

    // MARK: - Spectrum front end

    private struct Peak {
        var midi: Double
        var magnitude: Double
    }

    private struct Frame {
        var peaks: [Peak]
        /// Sum of the squared magnitudes of every FFT bin in the frame.
        var energy: Double
    }

    private struct Spectrum {
        var frames: [Frame]
        var rate: Double
        var hop: Int
        /// Semitones the audio sits away from concert pitch, in [-0.5, 0.5).
        var tuning: Double

        var frameSeconds: Double { Double(hop) / rate }
    }

    private struct Profile {
        var chroma: [Double]
        /// Energy in pitched peaks over all spectral energy, 0...1.
        var keyness: Double
    }

    private struct Match {
        var key: MusicalKey
        var score: Double
        var runnerUp: Double
        var keyness: Double
    }

    /// Decimates, then FFTs the audio once, keeping the gated peaks of every frame so that windows of the
    /// track can be profiled without transforming again.
    private static func spectrum(samples: [Float], sampleRate: Double, seconds: Double?) -> Spectrum? {
        let decimation = max(1, Int(sampleRate / 11_025))
        let rate = sampleRate / Double(decimation)
        let available = samples.count / decimation
        let total = seconds.map { min(available, max(0, Int($0 * rate))) } ?? available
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
        var frames: [Frame] = []
        frames.reserveCapacity(max(0, (total - size) / hop + 1))
        var real = [Double](repeating: 0, count: size)
        var imag = [Double](repeating: 0, count: size)
        var magnitudes = [Double](repeating: 0, count: size / 2)

        var frame = 0
        while frame + size <= total {
            for i in 0..<size {
                let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(size - 1))
                real[i] = mono[frame + i] * window
                imag[i] = 0
            }
            FFT.transform(real: &real, imag: &imag)
            var frameMax = 0.0
            var energy = 0.0
            for bin in 1..<(size / 2) {
                let m = (real[bin] * real[bin] + imag[bin] * imag[bin]).squareRoot()
                magnitudes[bin] = m
                energy += m * m
                if m > frameMax { frameMax = m }
            }
            // Gate: only peaks that matter in this frame. Held noise and the floor do not vote.
            var peaks: [Peak] = []
            let floor = frameMax * 0.2
            if floor > 0 {
                for bin in 1..<(size / 2) {
                    let magnitude = magnitudes[bin]
                    guard magnitude >= floor else { continue }
                    let frequency = Double(bin) * rate / Double(size)
                    guard frequency >= 65, frequency <= 2_500 else { continue }
                    peaks.append(Peak(midi: 69 + 12 * log2(frequency / 440), magnitude: magnitude))
                }
            }
            frames.append(Frame(peaks: peaks, energy: energy))
            frame += hop
        }
        guard frames.count >= 3 else { return nil }
        return Spectrum(frames: frames, rate: rate, hop: hop, tuning: tuning(of: frames))
    }

    /// The magnitude-weighted circular mean of how far each peak sits from the nearest semitone.
    private static func tuning(of frames: [Frame]) -> Double {
        var sinSum = 0.0, cosSum = 0.0
        for frame in frames {
            for peak in frame.peaks {
                let offset = peak.midi - peak.midi.rounded()
                let angle = 2 * Double.pi * offset
                sinSum += sin(angle) * peak.magnitude
                cosSum += cos(angle) * peak.magnitude
            }
        }
        guard sinSum != 0 || cosSum != 0 else { return 0 }
        return atan2(sinSum, cosSum) / (2 * Double.pi)
    }

    // MARK: - Chroma, matching and confidence

    private static func profile(_ spectrum: Spectrum, range: Range<Int>) -> Profile? {
        var chroma = [Double](repeating: 0, count: 12)
        var envelope = [Double](repeating: 0, count: 12)
        var pitchedEnergy = 0.0
        var totalEnergy = 0.0
        for index in range {
            let frame = spectrum.frames[index]
            totalEnergy += frame.energy
            for peak in frame.peaks {
                // Compensate the track's tuning before assigning the peak to a semitone: a peak 30 cents
                // sharp belongs to the semitone below it, not to the one above.
                let corrected = peak.midi - spectrum.tuning
                let nearest = corrected.rounded()
                guard abs(corrected - nearest) < 0.45 else { continue }
                let note = Int(nearest)
                let magnitude = peak.magnitude
                chroma[Self.pitch(note)] += magnitude
                envelope[Self.pitch(note)] += magnitude
                // An octave below votes too, for a fundamental the mix (or the speakers) left out.
                // Deeper subharmonics are not added: on a bare triad they conjure up chords that are not there.
                chroma[Self.pitch(note - 12)] += magnitude * 0.5
                pitchedEnergy += magnitude * magnitude
            }
        }

        // Whitening: a pitch class that is always loud should not drown one that is only sometimes present.
        let meanEnvelope = envelope.reduce(0, +) / 12
        if meanEnvelope > 0 {
            for i in 0..<12 {
                chroma[i] /= (0.2 + envelope[i] / meanEnvelope).squareRoot()
            }
        }
        let peak = chroma.max() ?? 0
        guard peak > 0 else { return nil }
        return Profile(chroma: chroma.map { $0 / peak },
                       keyness: totalEnergy > 0 ? min(1, pitchedEnergy / totalEnergy) : 0)
    }

    private static func match(_ profile: Profile) -> Match? {
        // Correlate against all 24 rotations of both profiles.
        var scored: [(key: MusicalKey, score: Double)] = []
        for isMinor in [false, true] {
            let template = isMinor ? minorProfile : majorProfile
            for tonic in 0..<12 {
                let rotated = (0..<12).map { template[($0 - tonic + 12) % 12] }
                scored.append((MusicalKey(tonic: tonic, isMinor: isMinor), correlation(profile.chroma, rotated)))
            }
        }
        guard let best = scored.max(by: { $0.score < $1.score }), best.score.isFinite else { return nil }
        let runnerUp = scored.filter { $0.key != best.key }.map(\.score).max() ?? best.score

        // A major and its parallel minor are often a toss-up; dance music leans minor (rekordbox does this too).
        var key = best.key
        if !key.isMinor {
            let parallel = MusicalKey(tonic: key.tonic, isMinor: true)
            if let minor = scored.first(where: { $0.key == parallel })?.score,
               best.score - minor <= 0.1 {
                key = parallel
            }
        }
        return Match(key: key, score: best.score, runnerUp: runnerUp, keyness: profile.keyness)
    }

    /// How well the key found in overlapping windows agrees with the overall key: the fraction of the
    /// track that votes for it, with a relative major/minor counting half.
    private static func stability(of key: MusicalKey, in spectrum: Spectrum) -> Double {
        let frames = spectrum.frames.count
        let window = max(1, min(frames, Int(5 / spectrum.frameSeconds)))
        let hop = max(1, window / 2)
        var agreed = 0.0
        var total = 0.0
        var start = 0
        while true {
            let end = min(frames, start + window)
            if let profile = profile(spectrum, range: start..<end), let match = match(profile) {
                let weight = Double(end - start)
                agreed += weight * agreement(between: match.key, and: key)
                total += weight
            }
            if end == frames { break }
            start += hop
        }
        return total > 0 ? agreed / total : 0
    }

    private static func agreement(between a: MusicalKey, and b: MusicalKey) -> Double {
        if a == b { return 1 }
        if a.camelot.dropLast() == b.camelot.dropLast() { return 0.5 } // relative major/minor
        return 0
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
