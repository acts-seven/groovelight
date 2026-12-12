import Foundation

/// What phrase detection found: the section length, how strongly it stood out, and where the phrases begin.
public struct PhraseDetection: Sendable, Equatable {
    /// Bars in a phrase (a section length: one of `PhraseDetector.candidates`).
    public var bars: Int
    /// How clearly the phrase boundaries stood out from ordinary bar lines, 0...1.
    public var confidence: Double
    /// Bar indices (0 is the grid's first bar) where each detected phrase begins.
    public var phraseStarts: [Int]

    public init(bars: Int, confidence: Double, phraseStarts: [Int]) {
        self.bars = bars
        self.confidence = confidence
        self.phraseStarts = phraseStarts
    }
}

/// How many bars a phrase lasts, from where the music changes.
///
/// Dance and pop music is built from sections that are a multiple of four bars, and they repeat: 8, 16, 32, sometimes
/// 64. A DJ mixes on those boundaries. This measures how much the music changes at every bar line and asks which
/// multiple of four bars lines up with the strongest changes: the smallest length whose boundaries stand out is the
/// section length, because every multiple of it shares its boundaries.
public enum PhraseDetector {
    /// The lengths tried, in bars. 2 covers the short sections of hip-hop and pop.
    public static let candidates = [2, 4, 8, 16, 32, 64]

    /// Bars in a phrase, or nil when the audio is too short to judge or no length stands out.
    /// Kept for callers that only need the length; `detectPhrases` also reports confidence and the starts.
    public static func phraseBars(samples: [Float], sampleRate: Double, grid: BeatGrid) -> Int? {
        detectPhrases(samples: samples, sampleRate: sampleRate, grid: grid)?.bars
    }

    /// The phrase length with its confidence and where the phrases begin, or nil when the audio is too
    /// short to judge or no length stands out.
    public static func detectPhrases(samples: [Float], sampleRate: Double, grid: BeatGrid) -> PhraseDetection? {
        guard grid.bpm > 0, grid.secondsPerBeat.isFinite, grid.beatsPerBar > 0 else { return nil }
        let profiles = barProfiles(samples: samples, sampleRate: sampleRate, grid: grid)
        let bars = profiles.bands
        // Two bars of context on each side of a boundary.
        let context = 2
        guard bars.count > context * 2 + 8 else { return nil }

        // How different the music is across each bar line.
        var novelty = [Double](repeating: 0, count: bars.count)
        for b in context..<(bars.count - context) {
            var sum = 0.0
            for band in 0..<bars[b].count {
                var before = 0.0, after = 0.0
                for k in (b - context)..<b { before += bars[k][band] }
                for k in b..<(b + context) { after += bars[k][band] }
                let delta = before / Double(context) - after / Double(context)
                sum += delta * delta
            }
            novelty[b] = sum.squareRoot()
        }
        // A drum-pattern change marks a section even when the timbre stays put.
        addKickNovelty(profiles.kick, to: &novelty, context: context)

        let judged = novelty[context..<(bars.count - context)]
        guard mean(judged) > 0 else { return nil }

        // Phrase boundaries are counted from the grid's phrase-start offset, not from bar 0.
        let start = max(0, grid.phraseStartBar)
        var contrast: [Int: Double] = [:]
        for length in candidates {
            let boundaries = stride(from: start + length, to: bars.count - context, by: length)
                .filter { $0 >= context }
            guard boundaries.count >= 2 else { continue }
            let atBoundaries = boundaries.reduce(0.0) { $0 + novelty[$1] } / Double(boundaries.count)
            let elsewhere = stride(from: context, to: bars.count - context, by: 1)
                .filter { ((($0 - start) % length) + length) % length != 0 }
            guard !elsewhere.isEmpty else { continue }
            let rest = elsewhere.reduce(0.0) { $0 + novelty[$1] } / Double(elsewhere.count)
            guard rest > 0 else { continue }
            contrast[length] = atBoundaries / rest
        }
        guard let best = contrast.values.max(), best > 1.25 else { return nil }
        // The smallest length that stands out almost as clearly as the best one: its multiples share its
        // boundaries, so a larger one would only be a multiple of the section.
        let threshold = max(1.25, best * 0.8)
        guard let phrase = candidates.first(where: { (contrast[$0] ?? 0) >= threshold }) else { return nil }
        // How far the winner's boundaries stand above the rest: 0 at no contrast (a ratio of 1),
        // 0.5 at twice the novelty, 1 at three times or more.
        let confidence = min(1, max(0, ((contrast[phrase] ?? best) - 1) / 2))

        // Every phrase that fits in the analysed audio, from where the first one begins.
        var phraseStarts: [Int] = []
        var bar = start
        while bar + phrase <= bars.count {
            phraseStarts.append(bar)
            bar += phrase
        }
        return PhraseDetection(bars: phrase, confidence: confidence, phraseStarts: phraseStarts)
    }

    /// Adds the change in kick-onset strength across each bar line to `novelty`, weighted like the
    /// spectral change (each is normalised by its mean over the judged bars).
    private static func addKickNovelty(_ kick: [Double], to novelty: inout [Double], context: Int) {
        guard kick.count == novelty.count, kick.count > context * 2 else { return }
        var kickNovelty = [Double](repeating: 0, count: kick.count)
        for b in context..<(kick.count - context) {
            var before = 0.0, after = 0.0
            for k in (b - context)..<b { before += kick[k] }
            for k in b..<(b + context) { after += kick[k] }
            kickNovelty[b] = abs(before - after) / Double(context)
        }
        let judged = context..<(kick.count - context)
        let kickMean = mean(kickNovelty[judged])
        guard kickMean > 0 else { return }
        let spectralMean = mean(novelty[judged])
        let scale = spectralMean > 0 ? spectralMean / kickMean : 1
        for b in judged { novelty[b] += kickNovelty[b] * scale }
    }

    private static func mean(_ values: some Sequence<Double>) -> Double {
        var sum = 0.0
        var count = 0
        for value in values { sum += value; count += 1 }
        return count > 0 ? sum / Double(count) : 0
    }

    /// Per-bar features: the mean of twelve log-spaced band energies (40 Hz to 10 kHz), and the mean
    /// kick-onset strength (the rise of 40-120 Hz energy) over each bar of the grid.
    static func barProfiles(samples: [Float], sampleRate: Double, grid: BeatGrid) -> (bands: [[Double]], kick: [Double]) {
        guard sampleRate > 0, samples.count > 8_192 else { return ([], []) }
        let decimation = max(1, Int(sampleRate / 11_025))
        let rate = sampleRate / Double(decimation)
        let total = samples.count / decimation
        let size = 1_024
        let hop = 512
        guard total >= size * 2 else { return ([], []) }
        var mono = [Double](repeating: 0, count: total)
        for i in 0..<total {
            var sum = 0.0
            for j in 0..<decimation { sum += Double(samples[i * decimation + j]) }
            mono[i] = sum / Double(decimation)
        }
        let frameCount = (total - size) / hop + 1
        let bands = 12
        let logRange = log(10_000.0 / 40.0)
        var real = [Double](repeating: 0, count: size)
        var imag = [Double](repeating: 0, count: size)
        var window = [Double](repeating: 0, count: size)
        for i in 0..<size { window[i] = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(size - 1)) }

        var bars: [[Double]] = []
        var kicks: [Double] = []
        var current = [Double](repeating: 0, count: bands)
        var currentKick = 0.0
        var frames = 0
        var bar = 0
        var previousLow = 0.0
        for frame in 0..<frameCount {
            let time = Double(frame * hop + size / 2) / rate
            let frameBar = max(0, grid.beatIndex(at: time) / max(1, grid.beatsPerBar))
            if frameBar != bar {
                if frames > 0 {
                    bars.append(current.map { $0 / Double(frames) })
                    kicks.append(currentKick / Double(frames))
                }
                current = [Double](repeating: 0, count: bands)
                currentKick = 0
                frames = 0
                bar = frameBar
            }
            for i in 0..<size {
                real[i] = mono[frame * hop + i] * window[i]
                imag[i] = 0
            }
            FFT.transform(real: &real, imag: &imag)
            var low = 0.0
            for bin in 1..<(size / 2) {
                let frequency = Double(bin) * rate / Double(size)
                guard frequency >= 40, frequency <= 10_000 else { continue }
                let power = real[bin] * real[bin] + imag[bin] * imag[bin]
                let band = min(bands - 1, Int(log(frequency / 40) / logRange * Double(bands)))
                current[band] += log(1 + power)
                if frequency <= 120 { low += power }
            }
            // Only the rise counts: a kick's attack, not its decay or a sustained bass note.
            let lowEnergy = log(1 + low)
            currentKick += max(0, lowEnergy - previousLow)
            previousLow = lowEnergy
            frames += 1
        }
        if frames > 0 {
            bars.append(current.map { $0 / Double(frames) })
            kicks.append(currentKick / Double(frames))
        }
        return (bars, kicks)
    }
}
