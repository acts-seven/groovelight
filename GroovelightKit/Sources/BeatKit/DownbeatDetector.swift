import Foundation

/// Which beat of the bar is the musical 1, and where phrases start.
///
/// A tempo comb finds a beat; it does not know which beat begins the bar. This detector looks for
/// places where the music changes: 12 log-spaced spectral bands at every beat and half-beat, novelty at
/// 1/2/4/8 bars, and only the local peaks of that novelty. The eight positions in a bar are scored by the
/// peaks landing on them; a winner on a half-beat means the grid was on the off-beat.
public struct DownbeatResult: Sendable, Equatable {
    /// The grid with its anchor moved onto the musical downbeat (whole beats keep the beat times, a
    /// half-beat shift moves the grid onto the kick).
    public var grid: BeatGrid
    /// How much stronger the winning bar position was than the runner-up (1 = no evidence, higher = clearer).
    public var confidence: Double
    /// Strong four-bar changes on downbeats, in seconds.
    public var phraseStarts: [TimeInterval]
}

public enum DownbeatDetector {
    /// Adjusts the grid from samples, using at most seconds of audio. Returns nil on silence / too little
    /// music; a weak or ambiguous result keeps the original grid.
    public static func adjust(samples: [Float], sampleRate: Double, grid: BeatGrid,
                              seconds: Double = 60, preserveBeatPhase: Bool = false) -> DownbeatResult? {
        guard grid.bpm > 0, grid.secondsPerBeat.isFinite else { return nil }
        let decimation = max(1, Int(sampleRate / 11_025))
        let rate = sampleRate / Double(decimation)
        let total = min(samples.count / decimation, Int(seconds * rate))
        let size = 1_024
        let hop = 512
        guard total >= size * 4, (total - size) / hop >= 32 else { return nil }

        var mono = [Double](repeating: 0, count: total)
        for i in 0..<total {
            var sum = 0.0
            for j in 0..<decimation { sum += Double(samples[i * decimation + j]) }
            mono[i] = sum / Double(decimation)
        }

        // One 12-band log-energy profile per frame (40 Hz ... 10 kHz).
        let frameCount = (total - size) / hop + 1
        let framesPerSecond = rate / Double(hop)
        let bands = 12
        let logRange = log(10_000.0 / 40.0)
        var profiles = [[Double]](repeating: [Double](repeating: 0, count: bands), count: frameCount)
        var real = [Double](repeating: 0, count: size)
        var imag = [Double](repeating: 0, count: size)
        for frame in 0..<frameCount {
            for i in 0..<size {
                let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(size - 1))
                real[i] = mono[frame * hop + i] * window
                imag[i] = 0
            }
            FFT.transform(real: &real, imag: &imag)
            var bandEnergy = [Double](repeating: 0, count: bands)
            for bin in 1..<(size / 2) {
                let frequency = Double(bin) * rate / Double(size)
                guard frequency >= 40, frequency <= 10_000 else { continue }
                let band = min(bands - 1, Int(log(frequency / 40) / logRange * Double(bands)))
                bandEnergy[band] += real[bin] * real[bin] + imag[bin] * imag[bin]
            }
            for b in 0..<bands { profiles[frame][b] = log(1 + bandEnergy[b]) }
        }

        // Half-beat positions, starting at the grid's phase in the first beat.
        let half = grid.secondsPerBeat / 2
        var base = grid.firstBeat.truncatingRemainder(dividingBy: grid.secondsPerBeat)
        if base < 0 { base += grid.secondsPerBeat }
        // Convert each musical boundary to an absolute frame. Rounding a hop once and
        // multiplying it accumulates more than a beat of phase error inside one excerpt.
        let count = max(0, Int((Double(frameCount) / framesPerSecond - base) / half))
        guard count >= 32 else { return DownbeatResult(grid: grid, confidence: 1, phraseStarts: []) }

        var positionProfiles = [[Double]](repeating: [Double](repeating: 0, count: bands), count: count)
        for j in 0..<count {
            let from = max(0, Int(((base + Double(j) * half) * framesPerSecond).rounded()))
            let to = min(frameCount, Int(((base + Double(j + 1) * half) * framesPerSecond).rounded()))
            guard to > from else { continue }
            for b in 0..<bands {
                var sum = 0.0
                for f in from..<to { sum += profiles[f][b] }
                positionProfiles[j][b] = sum / Double(to - from)
            }
        }

        // Novelty: how different the music is N half-beats before and after each position.
        var novelty = [Double](repeating: 0, count: count)
        var fourBar = [Double](repeating: 0, count: count)
        for scale in [1, 2, 4, 8] {
            let span = scale * 8 // bars of 4 beats = 8 half-beats each
            guard count > 2 * span + 2 else { continue }
            var distances = [Double](repeating: 0, count: count)
            for j in span..<(count - span) {
                var sum = 0.0
                for b in 0..<bands {
                    var before = 0.0, after = 0.0
                    for k in (j - span)..<j { before += positionProfiles[k][b] }
                    for k in j..<(j + span) { after += positionProfiles[k][b] }
                    let delta = before / Double(span) - after / Double(span)
                    sum += delta * delta
                }
                distances[j] = sum.squareRoot()
            }
            // Only local maxima count: a slow crescendo raises every position alike.
            var peaks = [Double](repeating: 0, count: count)
            var totalPeaks = 0.0
            for j in span..<(count - span) {
                if distances[j] > distances[j - 1], distances[j] >= distances[j + 1] {
                    peaks[j] = distances[j]
                    totalPeaks += distances[j]
                }
            }
            guard totalPeaks > 0 else { continue }
            for j in 0..<count where peaks[j] > 0 {
                let weight = peaks[j] / totalPeaks // each scale weighs the same
                novelty[j] += weight
                if scale == 4 { fourBar[j] = weight }
            }
        }

        // Score the eight positions in a bar: where the music changes, and where the kick is.
        var buckets = [Double](repeating: 0, count: 8)
        for j in 0..<count where novelty[j] > 0 { buckets[j % 8] += novelty[j] }
        // The kick's vote: the bar starts where the kick is. With a kick on every beat this only rules the
        // off-beats out; with a kick on one and three it picks the bar.
        let kick = KickDetector.onsetEnvelope(samples: samples, sampleRate: sampleRate)
        if !kick.isEmpty {
            var sums = [Double](repeating: 0, count: 8)
            var counts = [Int](repeating: 0, count: 8)
            for j in 0..<count {
                let frame = Int((base + Double(j) * half) * KickDetector.frameRate)
                guard frame >= 0, frame < kick.count else { continue }
                var strongest = 0.0
                for f in max(0, frame - 3)...min(kick.count - 1, frame + 3) { strongest = max(strongest, kick[f]) }
                sums[j % 8] += strongest
                counts[j % 8] += 1
            }
            let means = (0..<8).map { counts[$0] > 0 ? sums[$0] / Double(counts[$0]) : 0 }
            if let loudest = means.max(), loudest > 0 {
                for i in 0..<8 { buckets[i] += 1.5 * means[i] / loudest }
            }
        }
        let eligible = buckets.indices.filter { !preserveBeatPhase || $0.isMultiple(of: 2) }
        guard let winner = eligible.max(by: { buckets[$0] < buckets[$1] }), buckets[winner] > 0 else {
            return DownbeatResult(grid: grid, confidence: 1, phraseStarts: [])
        }
        let sorted = eligible.map { buckets[$0] }.sorted()
        let runnerUp = sorted[sorted.count - 2]
        let confidence = buckets[winner] / max(runnerUp, 1e-6)
        guard confidence >= (preserveBeatPhase ? 1.08 : 1.25) else {
            return DownbeatResult(grid: grid, confidence: confidence, phraseStarts: [])
        }

        // The anchor moves onto the winning position. A whole beat only renumbers beat 1, which shifts
        // phrase boundaries without changing the beat times; a half-beat moves the grid onto the kick.
        let anchor = base + Double(winner) * half
        let adjusted = BeatGrid(bpm: grid.bpm, firstBeat: anchor, confidence: grid.confidence,
                                beatsPerBar: grid.beatsPerBar, barsPerPhrase: grid.barsPerPhrase)
        let strongest = fourBar.max() ?? 0
        var phraseStarts: [TimeInterval] = []
        if strongest > 0 {
            for j in stride(from: winner, to: count, by: 8) where fourBar[j] >= strongest * 0.3 {
                phraseStarts.append(base + Double(j) * half)
            }
        }
        return DownbeatResult(grid: adjusted, confidence: confidence, phraseStarts: phraseStarts)
    }
}
