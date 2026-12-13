import AppKit
import BeatKit
import Foundation
import LibraryKit
import PlayerCore
import Observation

/// Measures BPM for songs that have no tempo, in the background, one song at a time.
/// While music plays only songs already in memory are analyzed; the rest wait for a pause, so a slow
/// external drive is never asked to read a whole song while another song is playing from it.
///
/// Power and heat are watched through notifications, not polled: on battery the backlog runs at the lowest
/// priority and waits when the charge is low (with hysteresis) or Low Power Mode is on; when the Mac runs hot
/// it slows down at `.fair` and waits at `.serious`/`.critical`.
@MainActor @Observable
final class TempoStore {
    /// A song that could not be measured, for the list the settings will show.
    struct FailedTrack: Identifiable, Hashable, Sendable {
        let id: Int64
        let title: String
        let reason: String
    }

    private(set) var measured = 0
    private(set) var total = 0
    /// Songs whose file could not be read, waiting out their quarantine before they are tried again.
    private(set) var failed = 0
    private(set) var isRunning = false
    /// Paused by the user, separately from the enabled toggle: enabled and paused means no work until resume.
    private(set) var isPaused = false
    /// Songs that failed this session, with why (the settings list). One entry per song, newest last.
    private(set) var failedTracks: [FailedTrack] = []
    /// The power state, kept current by IOPS/Low Power Mode notifications (the loop never polls IOKit).
    private(set) var power = PowerMonitor.State()
    /// How hot the Mac is, kept current by the thermal notification.
    private(set) var thermal = ThermalMonitor.pressure

    @ObservationIgnored private let database: LibraryDatabase
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The pass stop() cancelled: the next start() waits for it to unwind before it begins.
    @ObservationIgnored private var stopping: Task<Void, Never>?
    /// Bumped on every stop, so a pass that finishes late cannot clear the state of a newer one.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var priority: [Int64] = []
    /// Songs that could not be read this session (cleared when analysis restarts or a drive remounts).
    @ObservationIgnored private var skipped = Set<Int64>()
    @ObservationIgnored private var pace = AnalysisPace()
    /// Attempts per song across launches: a song that keeps failing is put aside instead of retried forever.
    @ObservationIgnored private var retries = TempoRetryLedger()
    @ObservationIgnored private let retriesURL: URL?
    // nonisolated(unsafe): deinit is nonisolated and still has to unregister them (they are only touched on the main actor).
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    @ObservationIgnored nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var monitor: Task<Void, Never>?

    init(database: LibraryDatabase) {
        self.database = database
        // The ledger lives beside the library, so retries survive relaunches. An in-memory library has no file.
        let path = database.writer.path
        retriesURL = path.hasPrefix("/")
            ? URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("TempoRetries.json")
            : nil
        retries = retriesURL.map(TempoRetryLedger.load(from:)) ?? TempoRetryLedger()
        startMonitors()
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

    deinit {
        monitor?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: PlaybackPrefs.tempoAnalysis)
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: PlaybackPrefs.tempoAnalysis)
        if enabled {
            isPaused = false
            start()
        } else {
            stop()
        }
    }

    /// Stops the work but stays enabled: resume() carries on.
    func pause() {
        guard !isPaused else { return }
        isPaused = true
        stop()
    }

    /// Carries on after pause().
    func resume() {
        guard isPaused else { return }
        isPaused = false
        if isEnabled { start() }
    }

    /// Analyze these songs next (the one playing and the one after it).
    func prioritize(_ ids: [Int64]) {
        priority = ids + priority.filter { !ids.contains($0) }
        if task == nil, isEnabled { start() }
    }

    @ObservationIgnored var onSavedAnalysis: (@MainActor (Int64) -> Void)?

    /// Whether music is playing (set by the app): the backlog waits for a pause.
    @ObservationIgnored var isPlaying: @MainActor () -> Bool = { false }

    private static let playingRecheck = Duration.seconds(10)
    private static let paceRecheck = Duration.seconds(5)
    /// How long a song that used up its attempts is left alone (the backlog query itself waits a week).
    private static let deadQuarantineDays = 30

    // MARK: - Lifecycle

    private func start() {
        guard !isPaused, isEnabled, task == nil else { return }
        // A new pass: songs skipped earlier (a drive that was away) get another chance.
        skipped.removeAll()
        generation += 1
        let pass = generation
        let previous = stopping
        stopping = nil
        isRunning = true
        task = Task { [weak self] in
            // The old pass may still be unwinding (a decoder call does not stop instantly): wait for it, so two
            // passes never read the same songs or race each other in the database.
            _ = await previous?.value
            guard let self, !Task.isCancelled, self.generation == pass else { return }
            await self.runPass(generation: pass)
            if self.generation == pass {
                self.task = nil
                self.isRunning = false
            }
        }
    }

    private func stop() {
        generation += 1
        if let task {
            stopping = task
            task.cancel()
        }
        task = nil
        isRunning = false
    }

    private func startMonitors() {
        power = PowerMonitor.source()
        thermal = ThermalMonitor.pressure
        monitor = Task { [weak self] in
            for await state in PowerMonitor.updates() {
                guard let self else { return }
                self.power = state
            }
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.thermal = ThermalMonitor.pressure }
        })
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.driveRemounted() }
        })
    }

    /// A drive came back: songs skipped because their file was away are worth trying again.
    private func driveRemounted() {
        skipped.removeAll()
        if task == nil, isEnabled, !isPaused { start() }
    }

    // MARK: - The pass

    /// What the analysis should do right now, feeding the current power and heat into the hysteresis.
    private func currentPace() -> AnalysisPace.Decision {
        pace.update(onBattery: power.onBattery, batteryLevel: power.batteryLevel, isCharging: power.isCharging,
                    lowPowerMode: power.isLowPowerMode, thermal: thermal)
    }

    /// Waits while the battery or the heat says to. Returns false when the pass was cancelled while waiting.
    private func waitForPace() async -> Bool {
        while !Task.isCancelled {
            switch currentPace() {
            case .pause:
                try? await Task.sleep(for: Self.paceRecheck)
            case .run, .slow:
                return true
            }
        }
        return false
    }

    private func runPass(generation pass: Int) async {
        jobs: while !Task.isCancelled, pass == generation {
            guard await waitForPace() else { return }
            let wanted = priority
            priority = []
            let skipped = self.skipped
            // Songs about to play that have a grid but no phrase length yet: each takes minutes of audio.
            let phraseIds = (try? await database.writer.read { try LibraryDatabase.trackIdsNeedingPhrase($0, among: wanted) }) ?? []
            for id in phraseIds where !Task.isCancelled {
                guard await waitForPace() else { return }
                await measurePhrase(trackId: id, isPlayingSong: id == wanted.first)
            }
            let eligible = wanted.filter { !skipped.contains($0) && !retries.isDead($0) }
            var ids = (try? await database.writer.read { try LibraryDatabase.trackIdsNeedingTempo($0, among: eligible) }) ?? []
            let fromBacklog = ids.isEmpty
            if fromBacklog {
                // Room for everything skipped or put aside, so a page of unreadable songs cannot hide the work.
                let limit = 10 + skipped.count + retries.count
                ids = (try? await database.writer.read {
                    try LibraryDatabase.trackIdsNeedingTempo($0, limit: limit)
                }) ?? []
                ids.removeAll { skipped.contains($0) || retries.isDead($0) }
            }
            guard !ids.isEmpty else { break }
            if fromBacklog, isPlaying() {
                try? await Task.sleep(for: Self.playingRecheck)
                continue
            }
            var progressed = false
            var attempted = 0
            for id in ids where !Task.isCancelled {
                guard await waitForPace() else { return }
                guard let track = try? await database.writer.read({ try Track.fetchOne($0, key: id) }) else { continue }
                let (url, start, end) = (track.url, track.startTime, track.endTime)
                let data = ReadAhead.shared.data(for: url)
                if data == nil, isPlaying() {
                    if fromBacklog { break } else { continue }
                }
                attempted += 1
                let decision = currentPace()
                let analyzing = Task.detached(priority: decision == .slow || power.onBattery ? .background : .utility) {
                    Result { try TempoAnalyzer.analyzeDetailed(url: url, start: start, end: end, data: data) }
                }
                let watcher = data != nil ? nil : Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(250))
                        if self?.isPlaying() == true { analyzing.cancel(); return }
                    }
                }
                // Cancelling the pass (stop, pause) cancels the decode too, instead of waiting it out.
                let result = await withTaskCancellationHandler {
                    await analyzing.value
                } onCancel: {
                    analyzing.cancel()
                }
                watcher?.cancel()
                guard !Task.isCancelled, generation == pass else { return }
                switch result {
                case .success(let analysis):
                    // A grid and key, or nils for silence / a tempo out of range: either way it is checked.
                    do {
                        try database.setAnalysis(analysis, trackId: id)
                        onSavedAnalysis?(id)
                    } catch {
                        self.skipped.insert(id)
                        recordFailure(id: id, title: track.title, error: error)
                        continue jobs
                    }
                    retries.recordSuccess(id)
                    saveRetries()
                    failedTracks.removeAll { $0.id == id }
                    progressed = true
                case .failure(let error) where error is CancellationError:
                    continue jobs
                case .failure(let error):
                    self.skipped.insert(id)
                    recordFailure(id: id, title: track.title, error: error)
                    // A file that is there but cannot be read (empty, truncated, a format no decoder opens)
                    // would be retried on every pass and stall the backlog: record it so the pass moves on.
                    // A missing file (an unplugged drive) is not held against the song, so it is measured as
                    // soon as the drive is back.
                    if FileManager.default.fileExists(atPath: url.path) {
                        let attempts = retries.recordFailure(id, reason: Self.reason(for: error))
                        saveRetries()
                        if attempts >= TempoRetryLedger.attemptLimit {
                            // Dead letter: put it aside for much longer than the week one failure waits.
                            quarantine(trackId: id)
                        } else {
                            try? database.markTempoFailed(trackId: id)
                        }
                        progressed = true
                    }
                }
                // A gentle pace on battery, and when the Mac is warm.
                if decision == .slow || power.onBattery { try? await Task.sleep(for: .seconds(2)) }
                if !priority.isEmpty { break }
            }
            // A whole batch with nothing measured or recorded means the drive itself is unavailable: stop
            // rather than spin on the same missing files. Anything recorded is new work for the next batch.
            if attempted > 0, !progressed, priority.isEmpty { break }
        }
    }

    /// Records a failed song for the UI list, one entry per song.
    private func recordFailure(id: Int64, title: String, error: any Error) {
        let failure = FailedTrack(id: id, title: title, reason: Self.reason(for: error))
        if let index = failedTracks.firstIndex(where: { $0.id == id }) {
            failedTracks[index] = failure
        } else {
            failedTracks.append(failure)
        }
    }

    private static func reason(for error: any Error) -> String {
        let text = error.localizedDescription
        return text.isEmpty ? String(describing: error) : text
    }

    private func saveRetries() {
        guard let retriesURL else { return }
        retries.save(to: retriesURL)
    }

    /// Leaves a song that used up its attempts alone for longer than the week a single failure waits. The
    /// column is a date and the backlog only returns rows older than a week, so a date in the future is a
    /// longer quarantine without a schema change.
    private func quarantine(trackId: Int64) {
        let until = Calendar.current.date(byAdding: .day, value: Self.deadQuarantineDays, to: .now) ?? .now
        try? database.writer.write { db in
            try db.execute(sql: "UPDATE track SET tempoFailedAt = ? WHERE id = ?", arguments: [until, trackId])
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
        let result = await withTaskCancellationHandler {
            await analyzing.value
        } onCancel: {
            analyzing.cancel()
        }
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let bars):
            do {
                try database.setPhraseBars(bars ?? track.barsPerPhrase ?? 8, trackId: trackId)
                onSavedAnalysis?(trackId)
                if let bars { NSLog("Groovelight: %@ has %d-bar phrases", track.title, bars) }
            } catch {
                recordFailure(id: trackId, title: track.title, error: error)
            }
        case .failure(let error):
            NSLog("Groovelight: phrase length of %@ could not be measured: %@", track.title, String(describing: error))
        }
    }
}
