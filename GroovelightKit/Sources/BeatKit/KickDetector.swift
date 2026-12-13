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
        let frames = Int(Double(low.count) * frameRate / rate)
        guard frames > 2 else { return [] }
        var energy = [Double](repeating: 0, count: frames)
        for f in 0..<frames {
            var sum = 0.0
            let begin = Int(Double(f) * rate / frameRate)
            let end = min(low.count, Int(Double(f + 1) * rate / frameRate))
            for i in begin..<end {
                let value = low[i]
                sum += value * value
            }
            energy[f] = sum / Double(max(1, end - begin))
        }
        // The rise in log energy is the attack: a sustained bass note lifts nothing after its first frame.
        var onset = [Double](repeating: 0, count: frames)
        onset[0] = log1p(energy[0])
        for f in 1..<frames {
            onset[f] = max(0, log(1 + energy[f]) - log(1 + energy[f - 1]))
        }
        return onset
    }

    /// Independent low-frequency attack candidates. Local thresholds retain quieter sections;
    /// a refractory interval avoids counting the decay of one kick twice.
    public static func attacks(in envelope: [Double]) -> [Double] {
        guard envelope.count >= 3 else { return [] }
        let block = 200
        var result: [(frame: Int, strength: Double)] = []
        for begin in stride(from: 0, to: envelope.count, by: block) {
            let local = envelope[max(0, begin - block)..<min(envelope.count, begin + 2 * block)].sorted()
            let cutoff = max(0.000002, local[local.count * 95 / 100] * 0.48,
                             local[local.count * 99 / 100] * 0.10)
            for i in begin..<min(begin + block, envelope.count) {
                let value = envelope[i]
                guard value >= cutoff, (i == 0 || value > envelope[i - 1]),
                      (i + 1 == envelope.count || value >= envelope[i + 1]) else { continue }
                if let previous = result.last, i - previous.frame < 11 {
                    if value > previous.strength { result[result.count - 1] = (i, value) }
                } else {
                    result.append((i, value))
                }
            }
        }
        return result.map { Double($0.frame) / frameRate }
    }

    public struct Attack: Sendable {
        public let time: Double
        public let strength: Double
        public let isPercussive: Bool
        let hasTransientAndBody: Bool
    }

    /// Measure a rapid broadband or upper-band attack followed by a bass body. One
    /// RMS value per 2 ms retains the transient of compressed audio without storing PCM.
    public static func attackEdges(samples: [Float], sampleRate: Double, envelope: [Double]) -> [Attack] {
        let coarse = attacks(in: envelope)
        guard !coarse.isEmpty, sampleRate >= 1_000 else { return [] }
        let hop = max(1, Int((sampleRate * 0.002).rounded()))
        let step = Double(hop) / sampleRate
        let count = samples.count / hop
        let alpha30 = 1 - exp(-2 * Double.pi * 30 / sampleRate)
        let alpha160 = 1 - exp(-2 * Double.pi * 160 / sampleRate)
        let alpha700 = 1 - exp(-2 * Double.pi * 700 / sampleRate)
        var wide = [Double](repeating: 0, count: count)
        var upper = wide, bass = wide
        var sub = 0.0, body = 0.0, low = 0.0, mid = 0.0
        for f in 0..<count {
            var w = 0.0, h = 0.0, b = 0.0
            for i in (f * hop)..<((f + 1) * hop) {
                let value = Double(samples[i])
                sub += alpha30 * (value - sub)
                body += alpha160 * (value - sub - body)
                low += alpha160 * (body - low)
                mid += alpha700 * (value - mid)
                w += value * value
                h += (value - mid) * (value - mid)
                b += low * low
            }
            wide[f] = sqrt(w / Double(hop))
            upper[f] = sqrt(h / Double(hop))
            bass[f] = sqrt(b / Double(hop))
        }
        return coarse.compactMap { time in
            let center = min(count - 1, Int((time / step).rounded()))
            let earliest = max(0, center - Int(0.065 / step))
            let end = min(count - 1, center + Int(0.055 / step))
            let history = max(0, earliest - Int(0.060 / step))...earliest
            func floorLevel(_ signal: [Double]) -> Double {
                if earliest == 0 { return 0 }
                let sorted = signal[history].sorted()
                return sorted[sorted.count / 3]
            }
            let baseWide = floorLevel(wide), baseHigh = floorLevel(upper), baseBass = floorLevel(bass)
            // -60 dBFS is 0.001 amplitude in normalized PCM.
            let peakWide = wide[earliest...end].max() ?? 0
            let peakBass = bass[center...end].max() ?? 0
            let rise = peakBass - baseBass
            guard peakWide >= 0.001, rise > 0.001 else { return nil }
            var foot = center
            var bestAttack = 0.0
            var leadingHigh = 0.0, highFrame = center
            let upperEnd = min(end, center + 2)
            for f in earliest...upperEnd {
                let previous = max(0, f - 2)
                let highRise = max(0, upper[f] - (f < 2 ? baseHigh : upper[previous]))
                if highRise > leadingHigh { leadingHigh = highRise; highFrame = f }
                let fullRise = max(0, wide[f] - (f < 2 ? baseWide : wide[previous]))
                // Earlier edges leading into the bass take precedence over its later oscillations.
                let novelty = max(highRise * 1.5, fullRise) / (1 + 0.010 * Double(center - f).magnitude)
                if novelty > bestAttack { bestAttack = novelty; foot = f }
            }
            if leadingHigh >= max(0.002, 2 * baseHigh, 0.035 * peakWide) {
                // Prefer a discrete click preceding the bass body over the later bass slope.
                foot = highFrame
                // A hat can arrive just ahead of the kick. If its transient has
                // decayed before a second click leading into the body, use that click.
                let next = highFrame + max(2, Int(0.008 / step))
                if next <= upperEnd {
                    var trough = upper[highFrame]
                    for f in next...upperEnd {
                        trough = min(trough, upper[f - 2])
                        let nextRise = upper[f] - upper[f - 2]
                        if trough < upper[highFrame] * 0.4,
                           nextRise > max(0.12 * leadingHigh, baseHigh * 0.5, 0.001),
                           upper[f] >= 0.16 * wide[f] {
                            foot = f
                            break
                        }
                    }
                }
            }
            let peakAt = foot
            let onsetLevel = max(0.001, max(baseWide * 1.4, wide[peakAt] * 0.12))
            let highLevel = max(0.001, max(baseHigh * 1.4, upper[peakAt] * 0.13))
            while foot > earliest, peakAt - foot < Int(0.025 / step),
                  wide[foot - 1] > onsetLevel || upper[foot - 1] > highLevel { foot -= 1 }
            let bassRatio = rise / max(peakWide, 0.001)
            let transient = bestAttack >= max(0.001, baseHigh * 0.17, baseWide * 0.08)
            let bodyFrames = bass[center...end].filter { $0 > baseBass + rise * 0.21 }.count
            let hasBody = bassRatio >= 0.12 && Double(bodyFrames) * step >= 0.012
            let coarseFoot = min(time, Double(foot) * step)
            let nativeFoot = TransientFoot.time(in: samples, rate: sampleRate, near: coarseFoot) ?? coarseFoot
            return Attack(time: nativeFoot, strength: rise * sqrt(max(bestAttack, 0.0001)),
                          isPercussive: transient && hasBody && KickTimbre.hasDrumBody(samples: samples, rate: sampleRate, onset: nativeFoot),
                          hasTransientAndBody: transient && hasBody)
        }
    }

    /// Earliest credible attack can be a pickup. Musical phase is never a cue prerequisite.
    public static func cueEdges(_ attacks: [Attack]) -> [Double] {
        let usable = attacks.filter(\.isPercussive)
        guard !usable.isEmpty else { return [] }
        let strengths = usable.map(\.strength).sorted()
        let upper = strengths[min(strengths.count - 1, Int(Double(strengths.count) * 0.87))]
        return usable.filter { $0.strength >= upper * 0.075 }.map(\.time)
    }

    /// Returns the acoustic cue even for a pickup outside the predicted beat phase.
    /// The grid parameter remains accepted for existing callers.
    public static func firstKick(samples: [Float], sampleRate: Double, grid _: BeatGrid? = nil) -> TimeInterval? {
        let envelope = onsetEnvelope(samples: samples, sampleRate: sampleRate)
        let attacks = attackEdges(samples: samples, sampleRate: sampleRate, envelope: envelope)
        return firstCue(samples: samples, sampleRate: sampleRate, attacks: attacks,
                        independentOnsets: OpeningOnsets.extract(samples, sampleRate: sampleRate))
    }

    /// Recover an earlier ambiguous attack only when two later, confidently classified
    /// kicks in this source have the same attack and body. The rhythm fit and terminal
    /// kick list continue to use the strict timbre classification.
    public static func firstCue(samples: [Float], sampleRate: Double, attacks: [Attack],
                                independentOnsets: [Double]) -> Double? {
        let strict = cueEdges(attacks)
        guard let first = strict.first, strict.count >= 2 else { return strict.first }
        let candidates = attacks.prefix { $0.time < first }.filter { $0.hasTransientAndBody && !$0.isPercussive }
        if !candidates.isEmpty {
            let references = stride(from: 0, to: strict.count, by: max(1, (strict.count+31)/32)).compactMap {
                CueRecurrence(samples: samples, rate: sampleRate, time: strict[$0])
            }
            for attack in candidates {
                // The independent low-body extractor gives a separate PCM onset.
                guard let onset = independentOnsets.lazy.filter({ abs($0-attack.time) <= 0.032 }).min(by: {
                    abs($0-attack.time) < abs($1-attack.time)
                }), let candidate = CueRecurrence(samples: samples, rate: sampleRate, time: onset) else { continue }
                var count = 0
                for reference in references where candidate.matches(reference) {
                    count += 1
                    if count >= 2 { return onset }
                }
            }
        }

        // A low-band envelope can timestamp a soft opening kick after its actual
        // transient. Recover that measured foot from the independent onset stream,
        // but only when a later strict kick has the same attack and bass body.
        let precursors = independentOnsets
            .filter { $0 < first && first - $0 <= 0.12 }
            .sorted()
        let laterReferences = strict.dropFirst().prefix(32).compactMap {
            CueRecurrence(samples: samples, rate: sampleRate, time: $0)
        }
        for onset in precursors {
            guard KickTimbre.hasDrumBody(samples: samples, rate: sampleRate, onset: onset),
                  let candidate = CueRecurrence(samples: samples, rate: sampleRate, time: onset),
                  laterReferences.contains(where: { candidate.matches($0) }) else { continue }
            return onset
        }
        return first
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
