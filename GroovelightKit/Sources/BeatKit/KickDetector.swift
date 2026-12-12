import Foundation

/// The kick drum as the anchor of a beat grid.
///
/// A tempo estimator finds how often beats come, not where the kick sits. The kick is the one voice that is
/// almost always on the beat in dance music, so the grid is placed on it: the phase is nudged onto the kick
/// attacks, and the kick's strength on each beat tells which beat of the bar is the one.
public enum KickDetector {
    /// One envelope value per 10 ms: fine enough to sit a beat on a kick attack.
    public static let frameRate: Double = 100
    /// The kick band: below this the bass line dominates, above it the toms and the mix do.
    public static let cutoff = 120.0

    /// Onset strength of the kick band, one value per 10 ms. Rises where a kick starts; silence gives zeros.
    public static func onsetEnvelope(samples: [Float], sampleRate: Double) -> [Double] {
        guard sampleRate > 0, samples.count > 1_024 else { return [] }
        // Averaging neighbouring samples is a crude low-pass and a cheap decimation: the kick band needs no more.
        let factor = max(1, Int(sampleRate / 2_000))
        let rate = sampleRate / Double(factor)
        var low = [Double](repeating: 0, count: samples.count / factor)
        guard low.count > 64 else { return [] }
        for i in 0..<low.count {
            var sum = 0.0
            for j in 0..<factor { sum += Double(samples[i * factor + j]) }
            low[i] = sum / Double(factor)
        }
        // Two one-pole low-passes at the cutoff, for a slope steep enough to keep the mids out.
        let alpha = 1 - exp(-2 * Double.pi * cutoff / rate)
        var first = 0.0, second = 0.0
        for i in 0..<low.count {
            first += alpha * (low[i] - first)
            second += alpha * (first - second)
            low[i] = second
        }
        let frame = max(1, Int(rate / frameRate))
        let frames = low.count / frame
        guard frames > 2 else { return [] }
        var energy = [Double](repeating: 0, count: frames)
        for f in 0..<frames {
            var sum = 0.0
            for i in 0..<frame {
                let value = low[f * frame + i]
                sum += value * value
            }
            energy[f] = sum / Double(frame)
        }
        // The rise in log energy is the attack: a sustained bass note lifts nothing after its first frame.
        var onset = [Double](repeating: 0, count: frames)
        for f in 1..<frames {
            onset[f] = max(0, log(1 + energy[f]) - log(1 + energy[f - 1]))
        }
        return onset
    }

    /// The first kick: where a song's beat really starts, after any intro that has none. With a grid the time is
    /// snapped onto the beat it belongs to, so a mix's cue stays on the grid. Nil when there is no clear kick.
    public static func firstKick(samples: [Float], sampleRate: Double, grid: BeatGrid? = nil) -> TimeInterval? {
        let envelope = onsetEnvelope(samples: samples, sampleRate: sampleRate)
        guard !envelope.isEmpty, let loudest = envelope.max(), loudest > 0 else { return nil }
        // A kick is an attack at least a third as strong as the strongest one: the noise floor never gets there.
        guard let frame = envelope.firstIndex(where: { $0 >= loudest * 0.35 }) else { return nil }
        let time = Double(frame) / frameRate
        guard let grid, grid.bpm > 0, grid.secondsPerBeat.isFinite else { return time }
        let snapped = grid.beatTime(Int(((time - grid.firstBeat) / grid.secondsPerBeat).rounded()))
        return abs(snapped - time) <= grid.secondsPerBeat / 4 ? snapped : time
    }

    /// Moves the grid's phase onto the kick attacks, by at most a quarter of a beat. Leaves it alone when the
    /// kick is not clearly somewhere else.
    public static func refinePhase(samples: [Float], sampleRate: Double, grid: BeatGrid) -> BeatGrid {
        let envelope = onsetEnvelope(samples: samples, sampleRate: sampleRate)
        guard envelope.count > 8, grid.secondsPerBeat.isFinite, grid.bpm > 0 else { return grid }
        let duration = Double(envelope.count) / frameRate
        let anchor = grid.firstBeat
        guard anchor < duration else { return grid }

        func score(_ offset: TimeInterval) -> Double {
            var total = 0.0
            var time = anchor + offset
            while time < 0 { time += grid.secondsPerBeat }
            while time < duration {
                let frame = Int((time * frameRate).rounded())
                if frame >= 0, frame < envelope.count { total += envelope[frame] }
                time += grid.secondsPerBeat
            }
            return total
        }

        let quarter = grid.secondsPerBeat / 4
        var best = 0.0
        var bestScore = score(0)
        let current = bestScore
        var offset = -quarter
        while offset <= quarter {
            let value = score(offset)
            if value > bestScore {
                bestScore = value
                best = offset
            }
            offset += 0.005
        }
        // Only move when the kick is clearly better somewhere else: a grid already on the kick stays put.
        guard best != 0, bestScore > current * 1.15 else { return grid }
        return BeatGrid(bpm: grid.bpm, firstBeat: anchor + best, confidence: grid.confidence,
                        beatsPerBar: grid.beatsPerBar, barsPerPhrase: grid.barsPerPhrase)
    }

    /// Kick strength on each beat of the grid (index 0 is the anchor): the strongest attack within 30 ms of it.
    public static func beatStrengths(samples: [Float], sampleRate: Double, grid: BeatGrid) -> [Double] {
        let envelope = onsetEnvelope(samples: samples, sampleRate: sampleRate)
        guard !envelope.isEmpty, grid.secondsPerBeat.isFinite, grid.bpm > 0 else { return [] }
        let duration = Double(envelope.count) / frameRate
        var strengths: [Double] = []
        var time = grid.firstBeat
        while time < 0 { time += grid.secondsPerBeat }
        while time < duration {
            let centre = Int((time * frameRate).rounded())
            var best = 0.0
            for frame in max(0, centre - 3)...min(envelope.count - 1, centre + 3) {
                best = max(best, envelope[frame])
            }
            strengths.append(best)
            time += grid.secondsPerBeat
        }
        return strengths
    }
}
