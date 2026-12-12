import BeatKit
import Foundation
import LibraryKit
import PlayerCore
import Observation

/// Measures BPM for songs that have no tempo, in the background, one song at a time.
/// While music plays only songs already in memory are analyzed; the rest wait for a pause, so a slow
/// external drive is never asked to read a whole song while another song is playing from it.
@MainActor @Observable
final class TempoStore {
    private(set) var measured = 0
    private(set) var total = 0
    /// Songs whose file could not be read, waiting out the week before they are tried again.
    private(set) var failed = 0
    private(set) var isRunning = false

    @ObservationIgnored private let database: LibraryDatabase
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var priority: [Int64] = []
    /// Songs that could not be read this session.
    @ObservationIgnored private var skipped = Set<Int64>()

    init(database: LibraryDatabase) {
        self.database = database
        Task { [weak self, database] in
            do {
                for try await progress in database.observe({ try LibraryDatabase.tempoProgress($0) }) {
                    self?.measured = progress.measured
                    self?.total = progress.total
                    self?.failed = progress.failed
                }
            } catch {}
        }
    }

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: PlaybackPrefs.tempoAnalysis)
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: PlaybackPrefs.tempoAnalysis)
        if enabled { start() } else { stop() }
    }

    /// Analyze these songs next (the one playing and the one after it).
    func prioritize(_ ids: [Int64]) {
        priority = ids + priority.filter { !ids.contains($0) }
        if task == nil, isEnabled { start() }
    }

    /// Whether music is playing (set by the app): the backlog waits for a pause.
    @ObservationIgnored var isPlaying: @MainActor () -> Bool = { false }

    private static let playingRecheck = Duration.seconds(10)
    private static let failureLimit = 8

    private func start() {
        guard task == nil else { return }
        isRunning = true
        task = Task { [weak self, database] in
            var failuresInARow = 0
            /// Songs recorded as unreadable in this batch: progress, so the pass carries on instead of
            /// giving up when a run of files cannot be read.
            var markedThisBatch = 0
            jobs: while let self, !Task.isCancelled {
                let wanted = self.priority
                self.priority = []
                markedThisBatch = 0
                let skipped = self.skipped
                // Songs about to play that have a grid but no phrase length yet: each takes minutes of audio.
                let phraseIds = (try? await database.writer.read { try LibraryDatabase.trackIdsNeedingPhrase($0, among: wanted) }) ?? []
                for id in phraseIds where !Task.isCancelled {
                    await self.measurePhrase(trackId: id, isPlayingSong: id == wanted.first)
                }
                var ids = (try? await database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, among: wanted) }) ?? []
                let fromBacklog = ids.isEmpty
                if fromBacklog {
                    ids = (try? await database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, limit: 10 + skipped.count) }) ?? []
                }
                ids.removeAll { skipped.contains($0) }
                guard !ids.isEmpty else { break }
                if fromBacklog, self.isPlaying() {
                    try? await Task.sleep(for: Self.playingRecheck)
                    continue
                }
                for id in ids where !Task.isCancelled {
                    // Battery-aware pacing: on battery the backlog runs at the lowest priority,
                    // one song at a time, and waits when the charge is low or Low Power Mode is on.
                    let power = PowerMonitor.source()
                    if power.onBattery, (power.batteryLevel ?? 100) < 20 || ProcessInfo.processInfo.isLowPowerModeEnabled {
                        try? await Task.sleep(for: .seconds(30))
                        continue
                    }
                    guard let track = try? await database.writer.read({ try Track.fetchOne($0, key: id) }) else { continue }
                    let (url, start, end) = (track.url, track.startTime, track.endTime)
                    let data = ReadAhead.shared.data(for: url)
                    if data == nil, self.isPlaying() {
                        if fromBacklog { break } else { continue }
                    }
                    let analyzing = Task.detached(priority: power.onBattery ? .background : .utility) {
                        Result { try TempoAnalyzer.analyzeDetailed(url: url, start: start, end: end, data: data) }
                    }
                    let watcher = data != nil ? nil : Task { [weak self] in
                        while !Task.isCancelled {
                            try? await Task.sleep(for: .milliseconds(250))
                            if self?.isPlaying() == true { analyzing.cancel(); return }
                        }
                    }
                    let result = await analyzing.value
                    watcher?.cancel()
                    switch result {
                    case .success(let analysis):
                        // A grid and key, or nils for silence / a tempo out of range: either way it is checked.
                        try? database.setAnalysis(analysis, trackId: id)
                        failuresInARow = 0
                    case .failure(let error) where error is CancellationError:
                        continue jobs
                    case .failure:
                        self.skipped.insert(id)
                        failuresInARow += 1
                        // A file that is there but cannot be read (empty, truncated, a format no decoder
                        // opens) would be retried on every pass and stall the backlog: record it so the pass
                        // moves on. A missing file (an unplugged drive) is not recorded, so it is measured
                        // as soon as the drive is back.
                        if FileManager.default.fileExists(atPath: url.path) {
                            try? database.markTempoFailed(trackId: id)
                            markedThisBatch += 1
                        }
                    }
                    if power.onBattery { try? await Task.sleep(for: .seconds(2)) } // a gentle pace
                    if !self.priority.isEmpty || failuresInARow >= Self.failureLimit { break }
                }
                // A run of failures with nothing recorded means the drive itself is unavailable (or the
                // same files keep failing): stop. Files recorded as unreadable are not retried, so the
                // next batch is new work and the pass goes on.
                if failuresInARow >= Self.failureLimit, self.priority.isEmpty, markedThisBatch == 0 { break }
            }
            self?.task = nil
            self?.isRunning = false
        }
    }

    /// Measures how many bars a phrase of a song lasts, from minutes of its audio, and stores it. The song
    /// playing is only measured from memory (reading minutes of it off the drive while it plays is what made
    /// playback stutter); the next song, and everything while paused, is read from disk.
    private func measurePhrase(trackId: Int64, isPlayingSong: Bool) async {
        guard let track = try? await database.writer.read({ try Track.fetchOne($0, key: trackId) }),
              let bpm = track.bpmExact ?? track.bpm.map(Double.init), bpm > 0, let phase = track.beatPhase else { return }
        let grid = BeatGrid(bpm: bpm, firstBeat: phase,
                            beatsPerBar: track.beatsPerBar ?? 4, barsPerPhrase: track.barsPerPhrase ?? 8)
        let (url, start, end) = (track.url, track.startTime, track.endTime)
        let data = ReadAhead.shared.data(for: url)
        if data == nil, isPlayingSong, isPlaying() { return }
        let analyzing = Task.detached(priority: .utility) {
            Result { try TempoAnalyzer.phraseBars(url: url, start: start, end: end, seconds: 240, grid: grid, data: data) }
        }
        let result = await analyzing.value
        switch result {
        case .success(let bars?):
            try? database.setPhraseBars(bars, trackId: trackId)
            NSLog("Groovelight: %@ has %d-bar phrases", track.title, bars)
        case .success(nil):
            // Nothing stood out: keep what the song has and stop asking for it.
            let kept = track.barsPerPhrase ?? 8
            try? database.setPhraseBars(kept, trackId: trackId)
            NSLog("Groovelight: no phrase length stood out for %@, keeping %d bars", track.title, kept)
        case .failure(let error):
            NSLog("Groovelight: phrase length of %@ could not be measured: %@", track.title, String(describing: error))
        }
    }

    private func stop() {
        task?.cancel()
        task = nil
        isRunning = false
    }
}