import Foundation

/// How many bars a phrase lasts, from where the music changes.
///
/// Dance and pop music is built from sections that are a multiple of four bars, and they repeat: 8, 16, 32, sometimes
/// 64. A DJ mixes on those boundaries. This measures how much the music changes at every bar line and asks which
/// multiple of four bars lines up with the strongest changes: the smallest length whose boundaries stand out is the
/// section length, because every multiple of it shares its boundaries.
public enum PhraseDetector {
    /// The lengths tried, in bars.
    public static let candidates = [4, 8, 16, 32, 64]

    /// Bars in a phrase, or nil when the audio is too short to judge or no length stands out.
    public static func phraseBars(samples: [Float], sampleRate: Double, grid: BeatGrid) -> Int? {
        guard grid.bpm > 0, grid.secondsPerBeat.isFinite, grid.beatsPerBar > 0 else { return nil }
        let bars = barProfiles(samples: samples, sampleRate: sampleRate, grid: grid)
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
        let judged = novelty[context..<(bars.count - context)]
        let overall = judged.reduce(0, +) / Double(judged.count)
        guard overall > 0 else { return nil }

        var contrast: [Int: Double] = [:]
        for length in candidates {
            let boundaries = stride(from: length, to: bars.count - context, by: length).filter { $0 >= context }
            guard boundaries.count >= 2 else { continue }
            let atBoundaries = boundaries.reduce(0.0) { $0 + novelty[$1] } / Double(boundaries.count)
            let elsewhere = stride(from: context, to: bars.count - context, by: 1).filter { $0 % length != 0 }
            guard !elsewhere.isEmpty else { continue }
            let rest = elsewhere.reduce(0.0) { $0 + novelty[$1] } / Double(elsewhere.count)
            guard rest > 0 else { continue }
            contrast[length] = atBoundaries / rest
        }
        guard let best = contrast.values.max(), best > 1.25 else { return nil }
        // The smallest length that stands out almost as clearly as the best one: its multiples share its
        // boundaries, so a larger one would only be a multiple of the section.
        let threshold = max(1.25, best * 0.8)
        return candidates.first { length in (contrast[length] ?? 0) >= threshold }
    }

    /// The mean of twelve log-spaced band energies (40 Hz to 10 kHz) over each bar of the grid.
    static func barProfiles(samples: [Float], sampleRate: Double, grid: BeatGrid) -> [[Double]] {
        guard sampleRate > 0, samples.count > 8_192 else { return [] }
        let decimation = max(1, Int(sampleRate / 11_025))
        let rate = sampleRate / Double(decimation)
        let total = samples.count / decimation
        let size = 1_024
        let hop = 512
        guard total >= size * 2 else { return [] }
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
        var current = [Double](repeating: 0, count: bands)
        var frames = 0
        var bar = 0
        for frame in 0..<frameCount {
            let time = Double(frame * hop + size / 2) / rate
            let frameBar = max(0, grid.beatIndex(at: time) / max(1, grid.beatsPerBar))
            if frameBar != bar {
                if frames > 0 { bars.append(current.map { $0 / Double(frames) }) }
                current = [Double](repeating: 0, count: bands)
                frames = 0
                bar = frameBar
            }
            for i in 0..<size {
                real[i] = mono[frame * hop + i] * window[i]
                imag[i] = 0
            }
            FFT.transform(real: &real, imag: &imag)
            for bin in 1..<(size / 2) {
                let frequency = Double(bin) * rate / Double(size)
                guard frequency >= 40, frequency <= 10_000 else { continue }
                let band = min(bands - 1, Int(log(frequency / 40) / logRange * Double(bands)))
                current[band] += log(1 + real[bin] * real[bin] + imag[bin] * imag[bin])
            }
            frames += 1
        }
        if frames > 0 { bars.append(current.map { $0 / Double(frames) }) }
        return bars
    }
}
