import AVFAudio
import Accelerate
import BeatKit
import GRDB
import Foundation
import SFBAudioEngine
import UniformTypeIdentifiers

/// What one pass over a song's audio found: tempo and beat phase, plus its musical key.
public struct AudioAnalysis: Sendable, Equatable, Codable {
    public var grid: BeatGrid?
    public var key: KeyEstimate?
    /// Where the first kick is: the cue a DJ starts the song from, after any intro without one.
    public var firstKick: TimeInterval?

    public var openingVerifications: [OpeningVerification]?
    public var trackTrend: TimingTrend?
    public var phraseOriginKnown: Bool?
    public var lastKick: Double?
    public var wholeNumberTempo: WholeNumberTempo?
    public var stability: GridStability?
    public var windows: [PulseWindow]?

    public init(grid: BeatGrid?, key: KeyEstimate?, firstKick: TimeInterval? = nil) {
        self.grid = grid
        self.key = key
        self.firstKick = firstKick
    }
}

/// Estimates a song's tempo, beat grid and key from its audio, for beat-matched mixing.
public enum TempoAnalyzer {
    /// Streams the playable region once. Only the opening and the current analysis window
    /// are retained as PCM. Times are relative to the start of the region.
    /// Callers that only save summary data can skip the final per-window diagnostic pass.
    public static func analyzeDetailed(url: URL, start: Double? = nil, end: Double? = nil,
                                       maxSeconds: Double? = nil, data: Data? = nil,
                                       includeWindows: Bool = true) throws -> AudioAnalysis {
        guard maxSeconds?.isFinite != false, (maxSeconds ?? 1) > 0 else { return AudioAnalysis(grid: nil, key: nil) }
        let (analysis, _) = try analyzeTrack(url: url, start: start, end: end, maxSeconds: maxSeconds,
                                             data: data, includeWindows: includeWindows) { receive in
            try stream(url: url, start: start, end: end, maxSeconds: maxSeconds, data: data, receive: receive)
        }
        return analysis
    }

    /// Each full-track PCM block feeds the original stereo peak reducer and mono detector once.
    /// Region boundaries keep their existing, independent rounding and seeking semantics.
    package static func analyzeForBatch(url: URL, start: Double?, end: Double?, data: Data?) throws
        -> (analysis: AudioAnalysis, overview: Data) {
        if (start ?? 0) == 0, end == nil {
            do {
                return try analyzeTrack(url: url, start: start, end: end, maxSeconds: nil,
                                        data: data, includeWindows: false) { receive in
                    var mono: [Float] = []
                    return try SourceWaveform.sharedOverview(url: url, data: data) { pcm in
                        guard let channels = pcm.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
                        let count = Int(pcm.frameLength)
                        mixDown(channels, frames: count, channelCount: Int(pcm.format.channelCount),
                               interleaved: pcm.format.isInterleaved, to: &mono, limit: count)
                        receive(mono, pcm.format.sampleRate)
                    }
                }
            } catch SourceWaveform.SharedPCMError.inconsistentLength {
                // Some codecs only know their true length at EOF.
            }
        }
        let analysis = try analyzeDetailed(url: url, start: start, end: end, data: data, includeWindows: false)
        try Task.checkCancellation()
        return (analysis, try SourceWaveform.batchOverview(url: url, start: start, end: end, data: data))
    }

    private static func analyzeTrack<Output>(url: URL, start: Double?, end: Double?, maxSeconds: Double?,
                                             data: Data?, includeWindows: Bool,
                                             readPCM: (_ receive: ([Float], Double) -> Void) throws -> Output) throws
        -> (AudioAnalysis, Output) {
        var windows: [PulseWindow] = []
        var independentOnsets: [Double] = []
        var landmarks: [RepeatedKick.Landmark] = []
        var cueCandidates: [Double] = []
        var opening: [Float] = []
        var buffer: [Float] = []
        var overlap: [Float] = []
        var position = 0
        var sampleRate = 0.0
        func measure(_ samples: [Float]) {
            if opening.isEmpty { opening = samples }
            let input = overlap + samples
            let offset = Double(position - overlap.count) / sampleRate
            let start = Double(position) / sampleRate
            let duration = Double(samples.count) / sampleRate
            let envelope = KickDetector.onsetEnvelope(samples: input, sampleRate: sampleRate)
            let independent = OpeningOnsets.candidates(input, sampleRate: sampleRate)
            independentOnsets.append(contentsOf: independent.compactMap(\.precise).map { offset+$0 }.filter { $0 >= start })
            landmarks.append(contentsOf: RepeatedKick.capture(samples: input, sampleRate: sampleRate,
                times: independent.map { $0.precise ?? $0.coarse }, offset: offset, from: start))
            let edges = KickDetector.attackEdges(samples: input, sampleRate: sampleRate, envelope: envelope)
            let percussion = edges.filter { $0.isPercussive && offset + $0.time >= start }
            let attacks = percussion.map { offset + $0.time }
            appendCues(to: &cueCandidates, edges: edges, samples: input, rate: sampleRate,
                       independent: independent.compactMap(\.precise), offset: offset, start: start)
            let estimate = attacks.count >= 6 && duration >= 3 ? TempoEstimator.estimate(samples: input, sampleRate: sampleRate) : nil
            let broadbandBeat = estimate.map { grid in
                let middle = Double(input.count) / (2 * sampleRate)
                return offset + grid.beatTime(Int(((middle - grid.firstBeat) / grid.secondsPerBeat).rounded()))
            }
            windows.append(PulseWindow(start: start, duration: duration, observedBPM: estimate?.bpm,
                                       kickTimes: attacks, kickStrengths: percussion.map(\.strength), observedBeat: broadbandBeat))
            position += samples.count
            overlap = Array(input.suffix(Int(sampleRate)))
        }
        let output = try readPCM { chunk, rate in
            sampleRate = rate
            buffer.append(contentsOf: chunk)
            let size = Int((windows.isEmpty ? 30.0 : 24.0) * rate)
            if buffer.count >= size {
                measure(Array(buffer.prefix(size)))
                buffer.removeFirst(size)
            }
        }
        if !buffer.isEmpty { measure(buffer) }
        let fitted = TrackPulse.fit(windows)
        var grid = fitted.0
        var repeated: RepeatedKick.Evidence?
        if let fit = grid, fitted.1 != .insufficient, let first = cueCandidates.first, let last = cueCandidates.last {
            // A consistent recurring drum can improve the displayed period even
            // when other passages disagree. Keep the original fade decision.
            let evidence = RepeatedKick.evidence(grid: fit, landmarks: landmarks, firstKick: first,
                lastKick: last, allowRefinement: true, periodOnly: fitted.1 != .stable)
            if let evidence { grid = evidence.grid }
            if fitted.1 == .stable { repeated = evidence }
        }
        let wholeNumber = grid.map { grid in
            func compare(_ onsets: [Double], rate: Double, method: String) -> WholeNumberTempo {
                var choice = WholeNumberTempo.compare(grid: grid, stability: fitted.1, firstKick: cueCandidates.first,
                                                      lastKick: cueCandidates.last, onsets: onsets, sampleRate: rate)
                choice.landmarkMethod = method
                return choice
            }
            if let repeated {
                let choice = compare(repeated.times, rate: 2/(0.00025+2/sampleRate), method: "repeatedKickCorrelation")
                if choice.decision != .insufficientEvidence { return choice }
            }
            return compare(independentOnsets, rate: sampleRate, method: "independentAttack")
        }
        if let wholeNumber, wholeNumber.decision == .selectedWhole { grid?.bpm = wholeNumber.wholeBPM }
        var phraseOriginKnown = false
        if var found = grid, fitted.1 == .stable {
            let active = windows.filter { $0.kickTimes.count >= 8 && ($0.duration >= 8) }
            // Sample separate musical sections rather than inferring every bar from an intro.
            let selected = Set([0, active.count / 2, max(0, active.count - 2)]).sorted()
            var votes = [Int: [Double]]()
            var changes: [Double] = []
            var votedThrough = -Double.infinity
            for index in selected where active.indices.contains(index) {
                try Task.checkCancellation()
                let offset = active[index].start
                guard offset >= votedThrough else { continue }
                let pcm: [Float]
                if offset == 0 { pcm = opening }
                else {
                    guard let section = try decode(url: url, start: (start ?? 0) + offset, end: end,
                                                   maxSeconds: min(42, (maxSeconds ?? .infinity) - offset), data: data) else { continue }
                    pcm = section.samples
                }
                votedThrough = offset + Double(pcm.count) / sampleRate
                var local = found
                local.firstBeat -= offset
                guard let result = DownbeatDetector.adjust(samples: pcm, sampleRate: sampleRate, grid: local,
                                                           preserveBeatPhase: true), result.confidence >= 1.08 else { continue }
                let beat = Int(((offset + result.grid.firstBeat - found.firstBeat) / found.secondsPerBeat).rounded())
                let position = (beat % 4 + 4) % 4
                votes[position, default: []].append(result.confidence)
                changes.append(contentsOf: result.phraseStarts.map { offset + $0 })
            }
            let ranked = votes.sorted { $0.value.count > $1.value.count }
            if let winner = ranked.first, winner.value.count >= 2,
               winner.value.count > (ranked.dropFirst().first?.value.count ?? 0) {
                let agreement = Double(winner.value.count) / Double(votes.values.reduce(0) { $0 + $1.count })
                let margin = winner.value.map { 1 - 1 / $0 }.reduce(0, +) / Double(winner.value.count)
                found.downbeatConfidence = min(1, agreement * (0.5 + margin))
                found.firstBeat += Double(winner.key) * found.secondsPerBeat
                // Repeated structural changes must support the same phrase offset. A
                // bar-only estimate carries no known phrase origin into the database.
                let bins = Dictionary(grouping: changes, by: { t -> Int in
                    let bar = Int(((t - found.firstBeat) / found.secondsPerBar).rounded())
                    return (bar % found.barsPerPhrase + found.barsPerPhrase) % found.barsPerPhrase
                }).sorted { $0.value.count > $1.value.count }
                if let best = bins.first, best.value.count >= 3,
                   best.value.count >= 2 * max(1, bins.dropFirst().first?.value.count ?? 0),
                   (best.value.max() ?? 0) - (best.value.min() ?? 0) >= 2 * found.secondsPerPhrase {
                    found.phraseStartBar = best.key
                    phraseOriginKnown = true
                }
            }
            grid = found
        }
        let key = sampleRate > 0 ? KeyDetector.detect(samples: opening, sampleRate: sampleRate) : nil
        var result = AudioAnalysis(grid: grid, key: key, firstKick: cueCandidates.first)
        result.wholeNumberTempo = wholeNumber
        result.phraseOriginKnown = phraseOriginKnown
        result.lastKick = cueCandidates.last
        if let grid, let kick = result.firstKick {
            let proof = openingEvidence(grid: grid, firstKick: kick, lastKick: result.lastKick, phrase: phraseOriginKnown,
                duration: Double(position)/sampleRate, sampleRate: sampleRate, onsets: independentOnsets, observedKicks: cueCandidates, repeated: repeated)
            result.trackTrend = proof.trend
            result.openingVerifications = proof.openings
        }
        result.stability = fitted.1
        if includeWindows {
            result.windows = grid.map { final in windows.map { $0.measured(bpm: final.bpm, phase: final.firstBeat) } } ?? fitted.2
        }
        return (result, output)
    }

    private static func appendCues(to result: inout [Double], edges: [KickDetector.Attack], samples: [Float],
                                   rate: Double, independent: [Double], offset: Double, start: Double) {
        let current = edges.filter { offset+$0.time >= start }
        let strict = KickDetector.cueEdges(current)
        if result.isEmpty, let earliest = strict.first,
           let recovered = KickDetector.firstCue(samples: samples, sampleRate: rate, attacks: current, independentOnsets: independent),
           recovered < earliest {
            result.append(offset+recovered)
        }
        result.append(contentsOf: strict.map { offset+$0 })
    }

    private static func openingEvidence(grid: BeatGrid, firstKick: Double, lastKick: Double?, phrase: Bool,
                                        duration: Double, sampleRate: Double, onsets: [Double], observedKicks: [Double],
                                        repeated: RepeatedKick.Evidence?) -> (trend: TimingTrend?, openings: [OpeningVerification]) {
        var trend = TimingTrend.throughLast(grid: grid, firstKick: firstKick, lastKick: lastKick,
                                            onsets: onsets, sampleRate: sampleRate)
        var result = openings(grid: grid, firstKick: firstKick, phraseOriginKnown: phrase,
                              duration: duration, onsets: onsets, observedKicks: observedKicks, sampleRate: sampleRate, trend: trend)
        for i in result.indices { result[i].landmarkMethod = "independentAttack" }
        // Include one 4 kHz correlation bin in addition to the native sample allowance.
        let effectiveRate = 2 / (0.00025 + 2/sampleRate)
        if let repeated {
            let templateTrend = TimingTrend.throughLast(grid: grid, firstKick: firstKick, lastKick: lastKick,
                                                       onsets: repeated.times, sampleRate: effectiveRate)
            let templates = openings(grid: grid, firstKick: firstKick, phraseOriginKnown: phrase,
                                     duration: duration, onsets: repeated.times, observedKicks: observedKicks,
                                     sampleRate: effectiveRate, trend: templateTrend)
            for i in result.indices {
                let raw = result[i]
                if templates[i].isVerified {
                    // Separate, unclustered attacks must also support this beat phase.
                    guard raw.matchedBeats*2 >= raw.beatCount, (raw.p95AbsoluteError ?? 1) <= 0.035,
                          raw.quarterMedians.allSatisfy({ abs($0 ?? 1) <= 0.015 }) else { continue }
                } else if raw.isVerified || templateTrend?.verified != true {
                    continue
                }
                result[i] = templates[i]
                result[i].landmarkMethod = "repeatedKickCorrelation"
                trend = templateTrend
            }
        }
        // Failed proofs only retain the compact 16-bar diagnostics. Different entries
        // using the same landmark method share one departure cache for this source.
        if let index = result.firstIndex(where: { $0.isVerified && $0.landmarkMethod == "independentAttack" }) {
            result[index].trackBeatEvidence = TrackBeatEvidence(grid: grid, onsets: onsets, observedKicks: observedKicks, sampleRate: sampleRate)
        }
        if let repeated, let index = result.firstIndex(where: { $0.isVerified && $0.landmarkMethod == "repeatedKickCorrelation" }) {
            result[index].trackBeatEvidence = TrackBeatEvidence(grid: grid, onsets: repeated.times, observedKicks: observedKicks, sampleRate: effectiveRate)
        }
        return (trend, result)
    }

    private static func openings(grid: BeatGrid, firstKick: Double, phraseOriginKnown: Bool, duration: Double,
                                 onsets: [Double], observedKicks: [Double], sampleRate: Double, trend: TimingTrend?) -> [OpeningVerification] {
        let bar = OpeningVerification.cue(grid: grid, firstKick: firstKick, phrase: false)
        let phrase = OpeningVerification.cue(grid: grid, firstKick: firstKick, phrase: true)
        let starts = phraseOriginKnown && abs(bar-phrase) > 0.001 ? [bar, phrase] : [bar]
        return starts.map { OpeningVerification.measure(grid: grid, cue: $0, duration: duration, onsets: onsets,
                                                       trackTrend: trend, sampleRate: sampleRate, observedKicks: observedKicks) }
    }

    /// Audit the exact values of a locked grid. This read-only pass never fits a new
    /// BPM or phase. It also locates the final kick independently of the saved grid.
    public static func verifyOpening(url: URL, start: Double? = nil, end: Double? = nil, grid: BeatGrid,
                                     firstKick: Double?, phraseOriginKnown: Bool, data: Data? = nil) throws -> [OpeningVerification] {
        guard grid.bpm.isFinite, (20...400).contains(grid.bpm), grid.firstBeat.isFinite else { return [] }
        var buffer: [Float] = [], overlap: [Float] = [], onsets: [Double] = [], cueCandidates: [Double] = []
        var landmarks: [RepeatedKick.Landmark] = []
        var position = 0, rate = 0.0
        func examine(_ pcm: [Float]) {
            let input = overlap + pcm
            let start = Double(position)/rate
            let offset = Double(position - overlap.count)/rate
            let independent = OpeningOnsets.candidates(input, sampleRate: rate)
            onsets.append(contentsOf: independent.compactMap(\.precise).map { offset+$0 }.filter { $0 >= start })
            landmarks.append(contentsOf: RepeatedKick.capture(samples: input, sampleRate: rate,
                times: independent.map { $0.precise ?? $0.coarse }, offset: offset, from: start))
            let envelope = KickDetector.onsetEnvelope(samples: input, sampleRate: rate)
            let edges = KickDetector.attackEdges(samples: input, sampleRate: rate, envelope: envelope)
            appendCues(to: &cueCandidates, edges: edges, samples: input, rate: rate,
                       independent: independent.compactMap(\.precise), offset: offset, start: start)
            position += pcm.count
            overlap = Array(input.suffix(Int(rate)))
        }
        try stream(url: url, start: start, end: end, maxSeconds: nil, data: data) { chunk, sampleRate in
            rate = sampleRate
            buffer.append(contentsOf: chunk)
            let size = Int(rate*24)
            if buffer.count >= size { examine(Array(buffer.prefix(size))); buffer.removeFirst(size) }
        }
        if !buffer.isEmpty { examine(buffer) }
        guard let kick = firstKick ?? cueCandidates.first, rate > 0 else { return [] }
        let repeated = cueCandidates.last.flatMap {
            RepeatedKick.evidence(grid: grid, landmarks: landmarks, firstKick: kick, lastKick: $0, allowRefinement: false)
        }
        return openingEvidence(grid: grid, firstKick: kick, lastKick: cueCandidates.last, phrase: phraseOriginKnown,
            duration: Double(position)/rate, sampleRate: rate, onsets: onsets, observedKicks: cueCandidates, repeated: repeated).openings
    }

    /// How many bars a phrase lasts (4, 8, 16, 32 or 64), from up to `seconds` of the file and an existing grid.
    /// Sections that long take minutes of audio, which is why this is a pass of its own.
    public static func phraseBars(url: URL, start: Double? = nil, end: Double? = nil, seconds: Double = 240,
                                  grid: BeatGrid, data: Data? = nil) throws -> Int? {
        guard let samples = try decode(url: url, start: start, end: end, maxSeconds: seconds, data: data) else { return nil }
        return PhraseDetector.phraseBars(samples: samples.samples, sampleRate: samples.rate, grid: grid)
    }

    /// Tempo only (the older API, kept for callers that do not need a key).
    public static func analyze(url: URL, start: Double? = nil, end: Double? = nil,
                               maxSeconds: Double = 30, data: Data? = nil) throws -> BeatGrid? {
        try analyzeDetailed(url: url, start: start, end: end, maxSeconds: maxSeconds, data: data).grid
    }

    private static func decode(url: URL, start: Double?, end: Double?, maxSeconds: Double,
                               data: Data?) throws -> (samples: [Float], rate: Double, duration: Double)? {
        var samples: [Float] = []
        var rate = 0.0
        try stream(url: url, start: start, end: end, maxSeconds: maxSeconds, data: data) { chunk, sampleRate in
            samples.append(contentsOf: chunk)
            rate = sampleRate
        }
        return samples.isEmpty ? nil : (samples, rate, Double(samples.count) / rate)
    }

    private static func stream(url: URL, start: Double?, end: Double?, maxSeconds: Double?, data: Data?,
                               receive: ([Float], Double) -> Void) throws {
        let decoder = if let data {
            try AudioDecoder(inputSource: InputSource(data: data), detectContentType: true,
                             mimeTypeHint: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType)
        } else {
            try AudioDecoder(url: url)
        }
        try decoder.open()
        defer { try? decoder.close() }
        let format = decoder.processingFormat
        let rate = format.sampleRate
        guard rate > 0 else { return }
        guard maxSeconds?.isFinite != false, (maxSeconds ?? 1) > 0, (start ?? 0).isFinite, (start ?? 0) >= 0,
              end?.isFinite != false else { return }
        let offset = start ?? 0
        let regionEnd = min(end ?? .infinity, decoder.length > 0 ? Double(decoder.length) / rate : .infinity)
        guard regionEnd > offset else { return }
        let duration = min(regionEnd - offset, maxSeconds ?? .infinity)
        var skip = AVAudioFramePosition(offset * rate)
        if skip > 0, decoder.supportsSeeking {
            try decoder.seek(to: skip)
            skip = 0
        }

        let capacity: AVAudioFrameCount = 16_384
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        let floatFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: format.channelCount)
        let converter = format.commonFormat == .pcmFormatFloat32 ? nil : floatFormat.flatMap { AVAudioConverter(from: format, to: $0) }
        let converted = floatFormat.flatMap { AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: capacity) }
        if format.commonFormat != .pcmFormatFloat32, converter == nil || converted == nil { return }

        while skip > 0 {
            try Task.checkCancellation()
            try decoder.decode(into: buffer, length: AVAudioFrameCount(min(skip, Int64(capacity))))
            guard buffer.frameLength > 0 else { return }
            skip -= Int64(buffer.frameLength)
        }
        let limit = duration.isFinite && duration * rate < Double(Int.max) ? Int((duration * rate).rounded()) : Int.max
        var count = 0
        var samples: [Float] = []
        while count < limit {
            try Task.checkCancellation()
            try decoder.decode(into: buffer, length: capacity)
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { break }
            if let converter, let converted {
                try converter.convert(to: converted, from: buffer)
                guard let channels = converted.floatChannelData else { break }
                mixDown(channels, frames: Int(converted.frameLength), channelCount: Int(converted.format.channelCount),
                       interleaved: converted.format.isInterleaved, to: &samples, limit: limit - count)
            } else if let channels = buffer.floatChannelData {
                mixDown(channels, frames: frames, channelCount: Int(format.channelCount),
                       interleaved: format.isInterleaved, to: &samples, limit: limit - count)
            } else {
                break
            }
            guard !samples.isEmpty else { break }
            receive(samples, rate)
            count += samples.count
        }
    }

    /// Overwrite a reusable mono block. The last block may be shorter than the decoder capacity.
    private static func mixDown(_ data: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int, channelCount: Int,
                                interleaved: Bool, to samples: inout [Float], limit: Int) {
        let count = min(frames, limit)
        if samples.count != count { samples = [Float](repeating: 0, count: count) }
        guard count > 0 else { return }
        let channels = max(1, channelCount)
        if channels == 1 {
            samples.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: data[0], count: count) }
        } else if channels == 2 {
            let left = data[0]
            let right = interleaved ? left + 1 : data[1]
            let stride = interleaved ? 2 : 1
            var half: Float = 0.5
            vDSP_vasm(left, stride, right, stride, &half, &samples, 1, vDSP_Length(count))
        } else {
            for frame in 0..<count {
                var sum: Float = 0
                for channel in 0..<channels {
                    sum += interleaved ? data[0][frame * channels + channel] : data[channel][frame]
                }
                samples[frame] = sum / Float(channels)
            }
        }
    }
}

public extension LibraryDatabase {
    /// Version 3 stores whole-track evidence and distinguishes beat, bar, and phrase confidence.
    static let analysisVersion = 3
    // A new algorithm is available to explicit per-track remeasurement. Never invalidate
    // the existing v2 catalog on launch just because a new analyzer ships.
    static let minimumAutomaticAnalysisVersion = 2

    /// Stores a measured tempo on a track (the file's own tag is not rewritten).
    func setBPM(_ bpm: Int?, trackId: Int64) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE track SET bpm = ?, bpmExact = ?, tempoCheckedAt = ?, tempoAnalysisVersion = ?,
                phraseCheckedAt = NULL WHERE id = ? AND COALESCE(gridLocked, 0) = 0
                """, arguments: [bpm, bpm.map(Double.init), Date.now, Self.analysisVersion, trackId])
        }
    }

    /// Puts measured songs back in the backlog so the next analysis pass also fills in beat phase and key.
    func clearTempoForReanalysis() throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE track SET tempoCheckedAt = NULL, tempoFailedAt = NULL, tempoAnalysisVersion = NULL,
                phraseCheckedAt = NULL, beatPhase = NULL, beatsPerBar = NULL, firstKickAt = NULL, lastKickAt = NULL,
                openingVerifications = NULL, gridStability = NULL, beatConfidence = NULL, downbeatConfidence = NULL, phraseStartBar = NULL,
                barsPerPhrase = NULL, keyTonic = NULL, keyMinor = NULL WHERE bpm IS NOT NULL AND COALESCE(gridLocked, 0) = 0
                """)
        }
    }

    /// Stores a hand-corrected beat grid. A manual edit counts as checked, and leaves the detected key alone.
    func setGrid(_ grid: BeatGrid, trackId: Int64) throws {
        try writer.write { db in
            // Record the exact source revision and values in the same transaction as the edit.
            // Confidence-only locks and a retry of the same edit are not timing corrections.
            let replacement: StatementArguments = [grid.bpm, grid.firstBeat, grid.beatsPerBar,
                                                  grid.barsPerPhrase, grid.phraseStartBar]
            try db.execute(sql: """
                INSERT INTO gridCorrection (
                    trackId, savedAt, sourcePath, fileSize, modifiedAt, startTime, endTime,
                    priorAnalysisVersion, priorLocked, priorBPM, priorPhase, priorMeter,
                    priorPhraseLength, priorPhraseStart, correctedBPM, correctedPhase,
                    correctedMeter, correctedPhraseLength, correctedPhraseStart
                )
                SELECT id, ?, COALESCE(audioPath, path), fileSize, modifiedAt, startTime, endTime,
                       tempoAnalysisVersion, COALESCE(gridLocked, 0), COALESCE(bpmExact, bpm),
                       beatPhase, beatsPerBar, barsPerPhrase, phraseStartBar, ?, ?, ?, ?, ?
                FROM track WHERE id = ? AND (
                    COALESCE(bpmExact, bpm) IS NOT ? OR beatPhase IS NOT ? OR
                    COALESCE(beatsPerBar, 4) IS NOT ? OR COALESCE(barsPerPhrase, 8) IS NOT ? OR
                    COALESCE(phraseStartBar, 0) IS NOT ?
                )
                """, arguments: [Date.now] + replacement + [trackId] + replacement)
            try db.execute(sql: """
                UPDATE track SET bpm = ?, bpmExact = ?, beatPhase = ?, beatsPerBar = ?, barsPerPhrase = ?,
                gridLocked = 1, openingVerifications = NULL, beatConfidence = ?, downbeatConfidence = ?, phraseStartBar = ?,
                tempoCheckedAt = COALESCE(tempoCheckedAt, ?), tempoAnalysisVersion = ?, phraseCheckedAt = NULL
                WHERE id = ?
                """, arguments: [Int(grid.bpm.rounded()), grid.bpm, grid.firstBeat, grid.beatsPerBar, grid.barsPerPhrase,
                                 grid.confidence, grid.downbeatConfidence, grid.phraseStartBar, Date.now, Self.analysisVersion, trackId])
        }
    }

    /// Stores everything one audio analysis found, so a single pass fills in the beat phase and key too.
    func setAnalysis(_ analysis: AudioAnalysis, trackId: Int64) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE track SET bpm = ?, bpmExact = ?, tempoCheckedAt = ?, tempoFailedAt = NULL,
                tempoAnalysisVersion = ?, phraseCheckedAt = NULL, beatPhase = ?, beatsPerBar = ?,
                barsPerPhrase = ?, firstKickAt = ?, lastKickAt = ?, keyTonic = ?, keyMinor = ?,
                gridStability = ?, beatConfidence = ?, downbeatConfidence = ?, phraseStartBar = ?, openingVerifications = ?
                WHERE id = ? AND COALESCE(gridLocked, 0) = 0
                """, arguments: [analysis.grid.map { Int($0.bpm.rounded()) }, analysis.grid?.bpm, Date.now,
                                 Self.analysisVersion,
                                 analysis.grid?.firstBeat, analysis.grid?.beatsPerBar, analysis.grid?.barsPerPhrase,
                                 analysis.firstKick, analysis.lastKick, analysis.key?.key.tonic,
                                 analysis.key.map { $0.key.isMinor }, analysis.stability?.rawValue,
                                 analysis.grid?.confidence, analysis.grid?.downbeatConfidence, analysis.phraseOriginKnown == true ? analysis.grid?.phraseStartBar : nil, try Self.encodedOpenings(analysis.openingVerifications), trackId])
        }
    }

    private static func encodedOpenings(_ verifications: [OpeningVerification]?) throws -> String? {
        try verifications.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
    }

    /// Only attach evidence to the same manual edit that was audited.
    @discardableResult
    func setOpeningVerifications(_ verifications: [OpeningVerification], forLockedGrid grid: BeatGrid, trackId: Int64, source: Track? = nil) throws -> Bool {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE track SET openingVerifications = ? WHERE id = ? AND gridLocked = 1
                AND bpmExact = ? AND beatPhase = ? AND beatsPerBar = ? AND barsPerPhrase = ?
                AND COALESCE(phraseStartBar, 0) = ?
                AND (? IS NULL OR (fileSize = ? AND modifiedAt = ? AND path = ? AND audioPath IS ? AND startTime IS ? AND endTime IS ?))
                """, arguments: [try Self.encodedOpenings(verifications), trackId, grid.bpm, grid.firstBeat,
                                 grid.beatsPerBar, grid.barsPerPhrase, grid.phraseStartBar, source?.id,
                                 source?.fileSize, source?.modifiedAt, source?.path, source?.audioPath, source?.startTime, source?.endTime])
            return db.changesCount == 1
        }
    }

    /// Puts one song back in the analysis backlog so it is measured again (its BPM tag is left alone).
    func clearTempo(trackId: Int64) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE track SET tempoCheckedAt = NULL, tempoFailedAt = NULL, tempoAnalysisVersion = NULL,
                phraseCheckedAt = NULL, beatPhase = NULL, beatsPerBar = NULL, firstKickAt = NULL, lastKickAt = NULL,
                openingVerifications = NULL, gridStability = NULL, beatConfidence = NULL, downbeatConfidence = NULL, phraseStartBar = NULL,
                barsPerPhrase = NULL, keyTonic = NULL, keyMinor = NULL WHERE id = ? AND COALESCE(gridLocked, 0) = 0
                """, arguments: [trackId])
        }
    }

    /// Stores how many bars a phrase of this song lasts, measured from minutes of its audio.
    func setPhraseBars(_ bars: Int, trackId: Int64) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE track SET phraseStartBar = CASE WHEN barsPerPhrase = ? THEN phraseStartBar ELSE NULL END,
                barsPerPhrase = ?, phraseCheckedAt = ? WHERE id = ? AND COALESCE(gridLocked, 0) = 0
                """, arguments: [bars, bars, Date.now, trackId])
        }
    }

    /// Records that a song's file could not be read, so the analysis pass moves on instead of retrying it
    /// on every pass. A later success clears it, and it is retried after a week (a repaired file is not lost).
    func markTempoFailed(trackId: Int64) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE track SET tempoFailedAt = ? WHERE id = ?", arguments: [Date.now, trackId])
        }
    }
}

public extension LibraryDatabase {
    /// Songs not analyzed yet, most recently added first. A BPM tag does not count as analyzed:
    /// the measured beat phase and key are what a beat-matched mix needs. A song whose file could not be
    /// read is left out for a week, so one broken file cannot stall the pass.
    static func trackIdsNeedingTempo(_ db: Database, limit: Int) throws -> [Int64] {
        // SQLite matches the partial index predicate literally. This is an internal integer constant.
        // Refresh track_tempoPending in a new migration if the automatic version advances.
        try Int64.fetchAll(db, sql: """
            SELECT id FROM track WHERE (tempoCheckedAt IS NULL
            OR tempoAnalysisVersion IS NULL OR tempoAnalysisVersion < \(minimumAutomaticAnalysisVersion))
            AND COALESCE(gridLocked, 0) = 0
            AND (tempoFailedAt IS NULL OR tempoFailedAt < datetime('now', '-7 days'))
            ORDER BY dateAdded DESC LIMIT ?
            """, arguments: [limit])
    }

    /// Which of `ids` still need measuring.
    static func trackIdsNeedingTempo(_ db: Database, among ids: [Int64]) throws -> [Int64] {
        guard !ids.isEmpty else { return [] }
        let found = Set(try Int64.fetchAll(db, sql: """
            SELECT id FROM track WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ",")))
            AND (tempoCheckedAt IS NULL OR tempoAnalysisVersion IS NULL OR tempoAnalysisVersion < ?)
            AND COALESCE(gridLocked, 0) = 0
            AND (tempoFailedAt IS NULL OR tempoFailedAt < datetime('now', '-7 days'))
            """, arguments: StatementArguments(ids + [minimumAutomaticAnalysisVersion])))
        return ids.filter(found.contains)
    }

    /// Which of `ids` have a measured grid but no phrase length yet.
    static func trackIdsNeedingPhrase(_ db: Database, among ids: [Int64]) throws -> [Int64] {
        guard !ids.isEmpty else { return [] }
        let found = Set(try Int64.fetchAll(db, sql: """
            SELECT id FROM track WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ",")))
            AND COALESCE(gridLocked, 0) = 0 AND (gridStability IS NULL OR gridStability = 'stable')
            AND phraseCheckedAt IS NULL AND tempoCheckedAt IS NOT NULL AND tempoAnalysisVersion >= ?
            AND bpm IS NOT NULL AND beatPhase IS NOT NULL
            """, arguments: StatementArguments(ids + [Int64(analysisVersion)])))
        return ids.filter(found.contains)
    }

    /// Number of songs already checked (a detected BPM or a confirmed undecodable file), out of the
    /// whole library (a BPM tag is not a check: phase and key are measured too), and how many are
    /// waiting out the week after a file could not be read. This is the progress row.
    static func tempoProgress(_ db: Database) throws -> (measured: Int, total: Int, failed: Int) {
        let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM track") ?? 0
        let measured = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM track WHERE tempoCheckedAt IS NOT NULL
            AND tempoAnalysisVersion IS NOT NULL AND tempoAnalysisVersion >= ?
            """, arguments: [minimumAutomaticAnalysisVersion]) ?? 0
        let failed = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM track WHERE tempoCheckedAt IS NULL
            AND tempoFailedAt IS NOT NULL AND tempoFailedAt >= datetime('now', '-7 days')
            """) ?? 0
        return (measured, total, failed)
    }
}
