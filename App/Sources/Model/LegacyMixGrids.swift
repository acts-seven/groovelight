import BeatKit
import Foundation
import GRDB
import LibraryKit

extension LibraryDatabase {
    /// Match the running library, including debug libraries. In-memory databases have no sidecar.
    var batchLibraryURL: URL? {
        let path = writer.path
        return path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: false) : nil
    }
}

/// Validate only the current and next Auto Mix entries. Older rows cannot distinguish
/// measurements from hand edits, so any replacement timing for those rows stays in memory.
@MainActor
final class LegacyMixGrids {
    private struct Fingerprint: Equatable, Sendable {
        let id: Int64
        let version: Int?
        let path: String
        let start: Double?
        let end: Double?
        let bytes: Int64
        let modified: Date
        let fileID: UInt64?
        let libraryDate: Date
        let libraryBytes: Int64

        nonisolated init(_ track: Track, version: Int?) throws {
            guard let id = track.id else { throw CocoaError(.fileNoSuchFile) }
            let file = try FileManager.default.attributesOfItem(atPath: track.url.path)
            guard let size = file[.size] as? NSNumber, let date = file[.modificationDate] as? Date else {
                throw CocoaError(.fileReadUnknown)
            }
            self.id = id
            self.version = version
            path = track.url.standardizedFileURL.path
            start = track.startTime
            end = track.endTime
            bytes = size.int64Value
            modified = date
            fileID = (file[.systemFileNumber] as? NSNumber)?.uint64Value
            libraryDate = track.modifiedAt
            libraryBytes = track.fileSize
        }
    }

    private let database: LibraryDatabase
    private let apply: (Track) -> Void
    private var demand: [Int64] = []
    private var pending: [Int64] = []
    private var worker: Task<Void, Never>?
    private var activeID: Int64?
    private var measurement: Task<(Fingerprint, AudioAnalysis)?, Error>?
    private var cache: [(Fingerprint, AudioAnalysis)] = []

    init(database: LibraryDatabase, apply: @escaping (Track) -> Void) {
        self.database = database
        self.apply = apply
    }

    func update(_ requested: [Int64]) {
        var ids = [Int64]()
        for id in requested.prefix(2) where !ids.contains(id) { ids.append(id) }
        guard demand != ids else { return }
        let previous = demand
        demand = ids
        pending.removeAll { !ids.contains($0) }
        for id in ids where !previous.contains(id) && !pending.contains(id) { pending.append(id) }
        if let activeID, !ids.contains(activeID) { measurement?.cancel() }
        startWorker()
    }

    private func startWorker() {
        guard worker == nil, !pending.isEmpty else { return }
        worker = Task { [weak self] in
            guard let self else { return }
            while !pending.isEmpty {
                let id = pending.removeFirst()
                activeID = id
                do { try await validate(id) }
                catch is CancellationError { }
                catch { NSLog("Groovelight: unable to validate Auto Mix grid for %lld: %@", id, error.localizedDescription) }
                measurement = nil
                activeID = nil
            }
            worker = nil
        }
    }

    /// Another edit can invalidate the evidence while the same item remains in the queue.
    func gridChanged(_ id: Int64) {
        guard demand.contains(id) else { return }
        if activeID == id { measurement?.cancel() }
        if !pending.contains(id) { pending.append(id) }
        startWorker()
    }

    /// Phrase fields a legacy validation may publish.
    struct PhraseMetadata: Equatable, Sendable {
        var barsPerPhrase: Int?
        var phraseStartBar: Int?
    }

    /// A re-analysis may refresh tempo, phase and cue metadata, but a measured phrase length wins over a new guess.
    /// The phrase origin is only meaningful for the phrase length it was measured with.
    static func mergedPhraseMetadata(measuredBarsPerPhrase: Int?, measuredPhraseStartBar: Int?,
                                     analysis: AudioAnalysis) -> PhraseMetadata {
        let analysedBars = analysis.grid?.barsPerPhrase
        // A row with no measured phrase takes this pass as a whole.
        guard let measuredBarsPerPhrase else {
            return PhraseMetadata(barsPerPhrase: analysedBars,
                                  phraseStartBar: analysis.phraseOriginKnown == true ? analysis.grid?.phraseStartBar : nil)
        }
        // The measured phrase length stands. Its origin only moves when this pass measured
        // the same phrase length; another guess cannot reinterpret where the phrase starts.
        let samePhraseLength = analysedBars == measuredBarsPerPhrase
        return PhraseMetadata(barsPerPhrase: measuredBarsPerPhrase,
                              phraseStartBar: samePhraseLength && analysis.phraseOriginKnown == true
                                  ? analysis.grid?.phraseStartBar : measuredPhraseStartBar)
    }

    private typealias Candidate = (track: Track, version: Int?)

    private nonisolated static func candidate(_ id: Int64, in db: Database) throws -> Candidate? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT * FROM track WHERE id = ? AND (
                (gridLocked = 1 AND openingVerifications IS NULL)
                OR (COALESCE(gridLocked, 0) = 0 AND tempoCheckedAt IS NOT NULL AND (
                    tempoAnalysisVersion = 2 OR
                    (tempoAnalysisVersion >= 3 AND gridStability = 'stable' AND openingVerifications IS NULL)
                ))
            )
            """, arguments: [id]) else { return nil }
        return (try Track(row: row), row["tempoAnalysisVersion"])
    }

    // Keep the final check and queue publication in the same main-actor turn as manual grid saves.
    private func latestCandidate(_ id: Int64) throws -> Candidate? {
        try database.writer.read { try Self.candidate(id, in: $0) }
    }

    private func validate(_ id: Int64) async throws {
        guard let (track, version) = try await database.writer.read({ try Self.candidate(id, in: $0) }),
              demand.contains(id) else { return }
        let lockedGrid: BeatGrid?
        if track.gridLocked == true {
            guard let bpm = track.bpmExact, let phase = track.beatPhase else { return }
            lockedGrid = BeatGrid(bpm: bpm, firstBeat: phase, beatsPerBar: track.beatsPerBar ?? 4,
                                  barsPerPhrase: track.barsPerPhrase ?? 8, downbeatConfidence: 1,
                                  phraseStartBar: track.phraseStartBar ?? 0, isLocked: true)
        } else {
            lockedGrid = nil
        }
        let cached = cache
        let libraryURL = database.batchLibraryURL
        let job = Task.detached(priority: .utility) { () throws -> (Fingerprint, AudioAnalysis)? in
            let key = try Fingerprint(track, version: version)
            if let lockedGrid {
                var audit = AudioAnalysis(grid: lockedGrid, key: nil)
                audit.openingVerifications = try TempoAnalyzer.verifyOpening(
                    url: track.url, start: track.startTime, end: track.endTime, grid: lockedGrid,
                    firstKick: track.gridStability == nil ? nil : track.firstKickAt, phraseOriginKnown: true)
                try Task.checkCancellation()
                return try key == Fingerprint(track, version: version) ? (key, audit) : nil
            }
            if let hit = cached.last(where: { $0.0 == key }) { return hit }
            try Task.checkCancellation()
            var analysis: AudioAnalysis
            if version == 2, let libraryURL,
               let hit = try? BatchAnalysisCache.analysis(libraryURL: libraryURL, url: track.url,
                                                         start: track.startTime, end: track.endTime) {
                analysis = hit
            } else {
                try Task.checkCancellation()
                // Stream from the fingerprinted path: a ReadAhead buffer can predate a file replacement.
                analysis = try TempoAnalyzer.analyzeDetailed(url: track.url, start: track.startTime, end: track.endTime)
            }
            try Task.checkCancellation()
            guard try key == Fingerprint(track, version: version) else { return nil }
            analysis.windows = nil
            return (key, analysis)
        }
        measurement = job
        guard let (key, result) = try await job.value, !job.isCancelled, demand.contains(id),
              let latest = try latestCandidate(id), latest.version == key.version else { return }
        var current = latest.track
        guard current.url.standardizedFileURL.path == key.path, current.startTime == key.start, current.endTime == key.end,
              current.modifiedAt == key.libraryDate, current.fileSize == key.libraryBytes else { return }
        if let lockedGrid {
            guard current.gridLocked == true, let proof = result.openingVerifications,
                  try database.setOpeningVerifications(proof, forLockedGrid: lockedGrid, trackId: id, source: track) else { return }
            current.openingVerifications = proof
            apply(current)
            return
        }
        guard current.gridLocked != true else { return }
        cache.removeAll { $0.0.id == id }
        cache.append((key, result))
        if cache.count > 8 { cache.removeFirst() }
        // Only a successfully measured grid supplies new tempo. Classification and cue fields must
        // always reflect this pass, including when the audio does not support synchronized playback.
        let phrase = Self.mergedPhraseMetadata(measuredBarsPerPhrase: current.barsPerPhrase,
                                               measuredPhraseStartBar: current.phraseStartBar,
                                               analysis: result)
        if let grid = result.grid {
            current.bpmExact = grid.bpm
            current.beatsPerBar = grid.beatsPerBar
        }
        current.barsPerPhrase = phrase.barsPerPhrase
        current.beatPhase = result.grid?.firstBeat
        current.openingVerifications = result.openingVerifications
        current.firstKickAt = result.firstKick
        current.lastKickAt = result.lastKick
        current.beatConfidence = result.grid?.confidence
        current.downbeatConfidence = result.grid?.downbeatConfidence
        current.gridStability = result.stability?.rawValue ?? "insufficient"
        current.phraseStartBar = phrase.phraseStartBar
        apply(current)
    }
}
