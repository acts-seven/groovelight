import AVFAudio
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

    public init(grid: BeatGrid?, key: KeyEstimate?, firstKick: TimeInterval? = nil) {
        self.grid = grid
        self.key = key
        self.firstKick = firstKick
    }
}

/// Estimates a song's tempo, beat grid and key from its audio, for beat-matched mixing.
public enum TempoAnalyzer {
    /// Analyzes at most `maxSeconds` of the file (the start, which is what a DJ cues from).
    /// Returns no grid for silence, a tempo out of range, or too little audio. `data` spares reading the disk.
    /// Tempo and key come from the same decoded samples, so one pass measures both.
    ///
    /// The grid is anchored on the kick: the phase is moved onto the kick attacks, and the bar starts where
    /// the kick and the music's changes agree. How many bars a phrase lasts needs minutes of audio, so it is
    /// measured separately, by `phraseBars(url:grid:)`.
    public static func analyzeDetailed(url: URL, start: Double? = nil, end: Double? = nil,
                                       maxSeconds: Double = 30, data: Data? = nil) throws -> AudioAnalysis {
        let samples = try decode(url: url, start: start, end: end, maxSeconds: maxSeconds, data: data)
        let estimated = samples.flatMap { TempoEstimator.estimate(samples: $0.samples, sampleRate: $0.rate) }
        var grid = estimated
        if let samples, var found = grid {
            // Beats sit on the kick attacks.
            found = KickDetector.refinePhase(samples: samples.samples, sampleRate: samples.rate, grid: found)
            // The comb finds a beat; the kick and the music's changes find which beat of the bar is 1.
            if let adjusted = DownbeatDetector.adjust(samples: samples.samples, sampleRate: samples.rate, grid: found) {
                found = adjusted.grid
            }
            grid = found
        }
        let key = samples.flatMap { KeyDetector.detect(samples: $0.samples, sampleRate: $0.rate) }
        let firstKick = samples.flatMap { KickDetector.firstKick(samples: $0.samples, sampleRate: $0.rate, grid: grid) }
        return AudioAnalysis(grid: grid, key: key, firstKick: firstKick)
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
                               data: Data?) throws -> (samples: [Float], rate: Double)? {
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
        guard rate > 0 else { return nil }
        // A cue track's region starts inside the file; never seek past its end.
        if let start, start > 0, decoder.supportsSeeking, AVAudioFramePosition(start * rate) < decoder.length {
            try decoder.seek(to: AVAudioFramePosition(start * rate))
        }
        let available = end.map { AVAudioFramePosition(($0 - (start ?? 0)) * rate) } ?? .max

        let capacity: AVAudioFrameCount = 16_384
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        let floatFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: format.channelCount)
        let converter = format.commonFormat == .pcmFormatFloat32 ? nil : floatFormat.flatMap { AVAudioConverter(from: format, to: $0) }
        let converted = floatFormat.flatMap { AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: capacity) }
        if format.commonFormat != .pcmFormatFloat32, converter == nil || converted == nil { return nil }

        var samples: [Float] = []
        let limit = min(Int(maxSeconds * rate), max(0, Int(available)))
        samples.reserveCapacity(min(limit, Int(rate) * 60))
        while samples.count < limit {
            try Task.checkCancellation()
            try decoder.decode(into: buffer, length: capacity)
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { break }
            if let converter, let converted {
                try converter.convert(to: converted, from: buffer)
                guard let channels = converted.floatChannelData else { break }
                append(channels, frames: Int(converted.frameLength), channelCount: Int(converted.format.channelCount),
                       interleaved: converted.format.isInterleaved, to: &samples, limit: limit)
            } else if let channels = buffer.floatChannelData {
                append(channels, frames: frames, channelCount: Int(format.channelCount),
                       interleaved: format.isInterleaved, to: &samples, limit: limit)
            } else {
                break
            }
        }
        return (samples, rate)
    }

    /// Mixes frames down to mono and appends them, keeping at most `limit` samples.
    private static func append(_ data: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int, channelCount: Int,
                               interleaved: Bool, to samples: inout [Float], limit: Int) {
        let count = min(frames, limit - samples.count)
        guard count > 0 else { return }
        let channels = max(1, channelCount)
        if interleaved {
            for frame in 0..<count {
                var sum: Float = 0
                for channel in 0..<channels { sum += data[0][frame * channels + channel] }
                samples.append(sum / Float(channels))
            }
        } else {
            for frame in 0..<count {
                var sum: Float = 0
                for channel in 0..<channels { sum += data[channel][frame] }
                samples.append(sum / Float(channels))
            }
        }
    }
}

public extension LibraryDatabase {
    /// The analysis a song's grid must come from to count as measured. Version 2 anchors the grid on the kick
    /// and the bar start on the kick's pattern; a hand-corrected grid counts as current too.
    static let analysisVersion = 2

    /// Stores a measured tempo on a track (the file's own tag is not rewritten).
    func setBPM(_ bpm: Int?, trackId: Int64) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE track SET bpm = ?, bpmExact = ?, tempoCheckedAt = ?, tempoAnalysisVersion = ?,
                phraseCheckedAt = NULL WHERE id = ?
                """, arguments: [bpm, bpm.map(Double.init), Date.now, Self.analysisVersion, trackId])
        }
    }

    /// Puts measured songs back in the backlog so the next analysis pass also fills in beat phase and key.
    func clearTempoForReanalysis() throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE track SET tempoCheckedAt = NULL, tempoFailedAt = NULL, tempoAnalysisVersion = NULL,
                phraseCheckedAt = NULL, beatPhase = NULL, beatsPerBar = NULL,
                barsPerPhrase = NULL, keyTonic = NULL, keyMinor = NULL WHERE bpm IS NOT NULL
                """)
        }
    }

    /// Stores a hand-corrected beat grid. A manual edit counts as checked, and leaves the detected key alone.
    func setGrid(_ grid: BeatGrid, trackId: Int64) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE track SET bpm = ?, bpmExact = ?, beatPhase = ?, beatsPerBar = ?, barsPerPhrase = ?,
                tempoCheckedAt = COALESCE(tempoCheckedAt, ?), tempoAnalysisVersion = ?, phraseCheckedAt = NULL
                WHERE id = ?
                """, arguments: [Int(grid.bpm.rounded()), grid.bpm, grid.firstBeat, grid.beatsPerBar, grid.barsPerPhrase,
                                 Date.now, Self.analysisVersion, trackId])
        }
    }

    /// Stores everything one audio analysis found, so a single pass fills in the beat phase and key too.
    func setAnalysis(_ analysis: AudioAnalysis, trackId: Int64) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE track SET bpm = ?, bpmExact = ?, tempoCheckedAt = ?, tempoFailedAt = NULL,
                tempoAnalysisVersion = ?, phraseCheckedAt = NULL, beatPhase = ?, beatsPerBar = ?,
                barsPerPhrase = ?, firstKickAt = ?, keyTonic = ?, keyMinor = ? WHERE id = ?
                """, arguments: [analysis.grid.map { Int($0.bpm.rounded()) }, analysis.grid?.bpm, Date.now,
                                 Self.analysisVersion,
                                 analysis.grid?.firstBeat, analysis.grid?.beatsPerBar, analysis.grid?.barsPerPhrase,
                                 analysis.firstKick, analysis.key?.key.tonic,
                                 analysis.key.map { $0.key.isMinor }, trackId])
        }
    }

    /// Puts one song back in the analysis backlog so it is measured again (its BPM tag is left alone).
    func clearTempo(trackId: Int64) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE track SET tempoCheckedAt = NULL, tempoFailedAt = NULL, tempoAnalysisVersion = NULL,
                phraseCheckedAt = NULL, beatPhase = NULL, beatsPerBar = NULL,
                barsPerPhrase = NULL, keyTonic = NULL, keyMinor = NULL WHERE id = ?
                """, arguments: [trackId])
        }
    }

    /// Stores how many bars a phrase of this song lasts, measured from minutes of its audio.
    func setPhraseBars(_ bars: Int, trackId: Int64) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE track SET barsPerPhrase = ?, phraseCheckedAt = ? WHERE id = ?",
                           arguments: [bars, Date.now, trackId])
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
        try Int64.fetchAll(db, sql: """
            SELECT id FROM track WHERE (tempoCheckedAt IS NULL
            OR tempoAnalysisVersion IS NULL OR tempoAnalysisVersion < ?)
            AND (tempoFailedAt IS NULL OR tempoFailedAt < datetime('now', '-7 days'))
            ORDER BY dateAdded DESC LIMIT ?
            """, arguments: [analysisVersion, limit])
    }

    /// Which of `ids` still need measuring.
    static func trackIdsNeedingTempo(_ db: Database, among ids: [Int64]) throws -> [Int64] {
        guard !ids.isEmpty else { return [] }
        let found = Set(try Int64.fetchAll(db, sql: """
            SELECT id FROM track WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ",")))
            AND (tempoCheckedAt IS NULL OR tempoAnalysisVersion IS NULL OR tempoAnalysisVersion < ?)
            AND (tempoFailedAt IS NULL OR tempoFailedAt < datetime('now', '-7 days'))
            """, arguments: StatementArguments(ids + [analysisVersion])))
        return ids.filter(found.contains)
    }

    /// Which of `ids` have a measured grid but no phrase length yet.
    static func trackIdsNeedingPhrase(_ db: Database, among ids: [Int64]) throws -> [Int64] {
        guard !ids.isEmpty else { return [] }
        let found = Set(try Int64.fetchAll(db, sql: """
            SELECT id FROM track WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ",")))
            AND phraseCheckedAt IS NULL AND tempoCheckedAt IS NOT NULL
            AND bpm IS NOT NULL AND beatPhase IS NOT NULL
            """, arguments: StatementArguments(ids)))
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
            """, arguments: [analysisVersion]) ?? 0
        let failed = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM track WHERE tempoCheckedAt IS NULL
            AND tempoFailedAt IS NOT NULL AND tempoFailedAt >= datetime('now', '-7 days')
            """) ?? 0
        return (measured, total, failed)
    }
}