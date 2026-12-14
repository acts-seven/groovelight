import AVFAudio
import BeatKit
import os
#if os(macOS)
import CoreAudio
#endif
import Foundation
import Observation
import SFBAudioEngine

public enum PlaybackState: Sendable {
    case stopped, playing, paused
}

/// How the two decks' volumes move across a crossfade.
public enum CrossfadeCurve: String, CaseIterable, Sendable {
    /// Equal power (the default): the two gains' squares sum to 1, so the loudness stays even.
    case equalPower
    /// Straight line: both gains change at the same rate.
    case linear
    /// Fast cut: the outgoing deck drops away quickly and the incoming one comes up fast.
    case fastCut

    /// Outgoing and incoming gains (0...1) at a crossfader position of 0 (first deck alone) to 1 (second alone).
    public func gains(at position: Double) -> (outgoing: Float, incoming: Float) {
        let p = min(max(position, 0), 1)
        switch self {
        case .equalPower:
            return (Float(cos(p * .pi / 2)), Float(sin(p * .pi / 2)))
        case .linear:
            return (Float(1 - p), Float(p))
        case .fastCut:
            let remaining = (1 - p) * (1 - p)
            return (Float(remaining), Float(1 - remaining))
        }
    }
}

/// Times the bass swap: a short trade around the middle of a fade, not a slow ramp over the whole of it.
enum BassSwapTiming {
    /// The trade's duration in seconds: two beats at 120 BPM by default.
    static let tradeSeconds: TimeInterval = 1

    /// The bass-swap progress (0...1, for `BassSwap.cutoffs`) at a fade progress, given how long the
    /// fade lasts. The trade is `trade` seconds centred on the midpoint, so the bass changes hands in
    /// a beat or two rather than drifting across the mix.
    static func progress(at fadeProgress: Double, fadeLength: TimeInterval, trade: TimeInterval = tradeSeconds) -> Double {
        guard fadeLength > 0, trade > 0 else { return fadeProgress < 0.5 ? 0 : 1 }
        let half = min(trade, fadeLength) / 2 / fadeLength
        return min(max((fadeProgress - (0.5 - half)) / (2 * half), 0), 1)
    }
}

/// What a running crossfade is playing, for the player bar's two waveforms: both songs' beat grids,
/// where each deck is in its song when the fade began, and how the incoming song is pitched.
public struct MixDisplay: Sendable, Equatable {
    public var outgoingGrid: BeatGrid?
    public var incomingGrid: BeatGrid?
    public var outgoingStart: TimeInterval
    public var incomingStart: TimeInterval
    /// The incoming deck's playback rate (1 with no tempo match).
    public var tempoRatio: Double
    public var startedAt: Date
    public var length: TimeInterval
    /// Both decks were launched against a measured boundary on the device clock.
    public var phaseAligned: Bool = false
    public var phraseAligned: Bool = false
    public var echoDelay: TimeInterval? = nil
    var scheduledHostTime: UInt64 = 0
    var renderStartError: TimeInterval?
    /// The player's speed setting: the fade runs length / rate of real time.
    public var rate: Double

    public func progress(elapsed: TimeInterval) -> Double {
        length > 0 ? min(max(elapsed * rate / length, 0), 1) : 1
    }

    public var progress: Double { progress(elapsed: Date.now.timeIntervalSince(startedAt)) }
}

/// Where the sound goes and whether it plays at the file's native sample rate (bit-perfect).
public struct OutputStatus: Equatable, Sendable {
    public var deviceName: String?
    public var deviceRate: Double = 0
    public var deviceBitDepth: Int?
    public var fileRate: Double?
    public var fileBitDepth: Int?
    /// Bit-perfect mode is on: native rate and format, with volume on the device or a digital fallback.
    public var isBitPerfect = false
    /// Why the current song is not played bit-perfect (empty when it is, or when the mode is off).
    public var notes: [String] = []
}

/// How songs are leveled (Sound Check style), from their ReplayGain tags or measured loudness.
public enum VolumeNormalization: String, Codable, CaseIterable, Sendable {
    case off
    /// Every song at the same loudness.
    case track
    /// Albums keep their own dynamics (album gain), songs without one use their track gain.
    case album
}

/// Main-actor facade over SFBAudioEngine: queue, gapless transitions, crossfade, EQ, speed, loudness, volume and the
/// spectrum tap.
///
/// Two decks, each an SFBAudioEngine player with its own graph:
/// `source -> time pitch (speed) -> loudness gain -> AVAudioUnitEQ (15 bands) -> main mixer (FFT tap) -> output`.
/// One deck plays; a crossfade starts the next song on the other deck and fades between them, then that deck plays on.
@MainActor
@Observable
public final class PlaybackController {
    public private(set) var state: PlaybackState = .stopped
    public private(set) var queue = PlayQueue()
    /// Position in the song as heard: what the engine has rendered, less the delay of the processing chain and the
    /// output device (the speed node alone holds back about 90 ms, even at normal speed).
    public private(set) var currentTime: TimeInterval = 0 {
        didSet { currentTimeUpdatedAt = .now }
    }
    /// When `currentTime` was last set, for `estimatedTime(at:)`.
    @ObservationIgnored private var currentTimeUpdatedAt = Date.now
    public private(set) var duration: TimeInterval = 0
    public private(set) var lastError: String?

    public var volume: Float = 0.8 {
        didSet {
            // Use the device's volume only when bit-perfect output exposes a volume control.
            if usesDeviceVolume {
                if !isSyncingDeviceVolume { device?.setVolume(volume) }
            }
            applyVolumes()
            onVolumeChanged?(volume)
        }
    }

    /// Bit-perfect playback: the output device follows each song's native sample rate and processing is bypassed.
    /// Volume uses the device when it has a control, otherwise the deck mixers provide a digital fallback.
    public var bitPerfect = false {
        didSet {
            guard bitPerfect != oldValue else { return }
            applyBitPerfect(wasOn: oldValue)
        }
    }

    /// With bit-perfect playback, keeps the device for this app alone (other sounds cannot change its rate).
    public var exclusiveAccess = false {
        didSet { updateExclusiveAccess() }
    }

    /// The output device and how the current song reaches it.
    public private(set) var output = OutputStatus()
    @ObservationIgnored private var isSyncingDeviceVolume = false
    /// The device's rate before bit-perfect mode changed it, put back when the mode is turned off.
    @ObservationIgnored private var originalDeviceRate: Double?
    /// The device bit-perfect mode captured, kept for startup-order diagnostics.
    @ObservationIgnored private var bitPerfectRateDevice: OutputDevice?
    /// The exact device and volume from before bit-perfect mode, restored through that device on exit.
    @ObservationIgnored private var originalDeviceVolume: (device: OutputDevice, volume: Float)?

    /// Seconds over which one song fades into the next (0: off, songs follow gaplessly).
    public var crossfadeDuration: TimeInterval = 0 {
        didSet { refreshEnqueuedNext(force: true) }
    }

    /// The volume curve a crossfade follows (equal power by default, as it always was).
    public var crossfadeCurve: CrossfadeCurve = .equalPower {
        didSet { applyVolumes() }
    }

    /// Beat-matched crossfade: the incoming song is pitched to the outgoing song's tempo while it fades in.
    public var beatmatchEnabled = false
    /// Key lock for beat-matched mixes: the tempo match preserves pitch (time pitch) instead of moving it with the
    /// speed (varispeed, the turntable way). Off by default, so a mix sounds as it always did.
    public var keyLockEnabled = false {
        didSet {
            guard keyLockEnabled != oldValue else { return }
            for deck in decks { deck.keyLock = keyLockEnabled }
        }
    }
    /// With beatmatch on, swap the low end during the fade instead of crossfading the whole mix equally.
    public var bassSwapEnabled = true
    /// Songs that follow each other on the same album play gaplessly even with crossfade on (live albums, DJ mixes).
    public var crossfadeSkipsSameAlbum = true {
        didSet { refreshEnqueuedNext(force: true) }
    }

    /// One listening mode owns both natural handoffs and Next. A saved manual fade
    /// duration must never enable, disable or set the length of an automatic mix.
    public var isAutomixing = false {
        didSet {
            guard isAutomixing != oldValue else { return }
            if !isAutomixing {
                completeFade()
                cancelTempoReturn()
                deck.setMatchRate(nil)
            }
            beatmatchEnabled = isAutomixing
            // Keep the transients intact. Swept filters move the kick peak and
            // pitch compensation smears its leading edge during the overlap.
            bassSwapEnabled = false
            keyLockEnabled = false
            crossfadeDuration = 0
        }
    }

    public var canMixNow: Bool {
        guard isAutomixing, state == .playing, !isMixing, pendingMixStart == nil,
              !stopsAfterCurrentItem, duration - currentTime > 1,
              let next = queue.nextForSkip else { return false }
        return canMix(to: next)
    }

    /// The transition lengths an explicit Next mix may use. This is the single source of truth for the app picker.
    public static let supportedTransitionBars = [8, 12, 16, 24]

    /// Bars in one natural Auto Mix phrase. Explicit Next uses nextTransitionBars instead.
    public var mixPhraseBars: Int = 16
    /// macOS enables one-shot Next mixes; shared-controller and iOS callers keep the legacy hard skip.
    public var oneShotNextEnabled = false
    /// Length of an explicit Next mix when Auto Mix is off. Unsupported values snap to the nearest supported length.
    public var nextTransitionBars: Int = 8 {
        didSet {
            let normalized = Self.supportedTransitionBars.min { abs($0 - nextTransitionBars) < abs($1 - nextTransitionBars) } ?? 8
            if normalized != nextTransitionBars { nextTransitionBars = normalized }
        }
    }
    /// Start a song (and bring one into a mix) on its first kick, rather than in whatever intro comes before it.
    public var cueAtFirstKick = true
    /// The next bar reserved by Next or the scheduled natural departure.
    public private(set) var pendingMixStart: TimeInterval?
    /// A future launch on the idle deck. Editing the queue cancels the launch.
    @ObservationIgnored private var armedMix: Task<Void, Never>?
    /// An explicit Next waiting for bit-perfect's device-rate restore before it may touch the idle deck.
    @ObservationIgnored private var pendingRequestedMix: PlayableItem?
    /// The song an armed (scheduled or one-shot) handoff will start, so a failure can be attributed and aborted.
    @ObservationIgnored private var armedItem: PlayableItem?
    @ObservationIgnored private var requestedMixWait: Task<Void, Never>?
    // Let the idle engine negotiate its source sample rate and render silence
    // before the cue, even when the main actor misses a ticker interval.
    private static let prepareLead: TimeInterval = 1.5
    private var pendingTransition: PlannedTransition?
    private var pendingTarget: PlayableItem?
    public var upcomingMixItem: PlayableItem? { pendingTarget ?? queue.nextForAutoAdvance }

    /// Playback speed (0.5 to 2), keeping the pitch.
    public var rate: Float = 1 {
        didSet {
            // Out of range: clamp (this setter runs again once with the clamped value). With @Observable, assigning
            // unconditionally here would recurse forever.
            if rate != oldValue { cancelArmedMix() }
            let clamped = min(max(rate, 0.5), 2)
            guard clamped == rate else { rate = clamped; return }
            for deck in decks { deck.setRate(bitPerfect ? 1 : rate) }
        }
    }

    /// Stops when the current song ends (sleep timer): the next song is selected but does not start.
    public var stopsAfterCurrentItem = false {
        didSet { refreshEnqueuedNext(force: true) }
    }
    /// Called when playback stopped because of `stopsAfterCurrentItem`.
    @ObservationIgnored public var onStoppedAfterItem: (() -> Void)?

    public var normalization: VolumeNormalization = .off {
        didSet { applyNormalization() }
    }

    /// Puts the current song's normalization gain on both decks (the other deck may already be fading in).
    private func applyNormalization() {
        for deck in decks { deck.setGain(gain(for: queue.current)) }
    }

    #if os(macOS)
    private var device: OutputDevice? { OutputDevice(id: deck.player.outputDeviceID) }
    #else
    /// The audio session's route ([OutputDevice] on iOS).
    private var device: OutputDevice? { OutputDevice.current }
    #endif

    /// Whether bit-perfect volume belongs on the device rather than in the deck mixers.
    private var usesDeviceVolume: Bool { bitPerfect && device?.volume != nil }

    /// Called when the volume changes (to remember it across launches).
    @ObservationIgnored public var onVolumeChanged: ((Float) -> Void)?
    /// Where a restored song starts when Play is pressed.
    @ObservationIgnored private var remainingSeekRetries = 0
    @ObservationIgnored private var pendingStartTime: TimeInterval?

    public var equalizerPreset: EQPreset = .flat {
        didSet { applyEqualizer() }
    }

    public var equalizerEnabled = false {
        didSet { applyEqualizer() }
    }

    private func applyEqualizer() {
        for deck in decks { deck.equalizer.apply(equalizerPreset, enabled: equalizerEnabled && !bitPerfect) }
    }

    public var repeatMode: RepeatMode {
        get { queue.repeatMode }
        set {
            if deferUntilRestored({ $0.repeatMode = newValue }) { return }
            queue.repeatMode = newValue
            refreshEnqueuedNext(force: true)
        }
    }

    public var isShuffled: Bool { queue.isShuffled }

    public var current: PlayableItem? { queue.current }

    /// Sample rate the engine renders at (the output device's rate). Files at other rates are resampled.
    public var outputSampleRate: Double {
        deck.player.outputNode.outputFormat(forBus: 0).sampleRate
    }

    /// Name of the current output device ("MacBook Pro Speakers", a DAC, ...).
    public var outputDeviceName: String? { device?.name }

    /// Called only by the explicit one-shot Next path, before it prepares the incoming deck.
    @ObservationIgnored public var onWillStartMix: (() -> Void)?
    /// Called when an item starts playing (manual start or gapless transition).
    @ObservationIgnored public var onItemStarted: ((PlayableItem) -> Void)?
    /// Called when an item stops being current, with the seconds actually listened to.
    @ObservationIgnored public var onItemFinished: ((PlayableItem, TimeInterval) -> Void)?
    /// A song could not be opened (and was skipped).
    @ObservationIgnored public var onItemFailed: ((PlayableItem) -> Void)?
    /// Output failures affect every source. Keep them separate from a missing or unreadable file.
    @ObservationIgnored public var onOutputFailed: ((String) -> Void)?
    @ObservationIgnored private var rateChange: Task<Void, Never>?
    // Cancelling a transport command cannot cancel a rate request already sent to Core Audio.
    @ObservationIgnored private var deviceChange: Task<Bool, Never>?
    @ObservationIgnored private var deviceChangeID: UInt64 = 0
    private let startAudio: (AudioPlayer, any PCMDecoding) throws -> Void

    public let analyzer = SpectrumAnalyzer()

    /// The two players; `deck` is the one playing the current song.
    @ObservationIgnored private let decks: [Deck]
    @ObservationIgnored private var activeIndex = 0

    /// Each deck's tempo-match fader (nil: at its own tempo), for tests and diagnostics.
    var deckMatchRateValues: [Float?] { decks.map(\.matchRateValue) }
    /// The idle deck, which receives the next handoff, for tests and diagnostics.
    var incomingDeck: Deck { decks[1 - activeIndex] }
    var deck: Deck { decks[activeIndex] }
    /// Which deck is playing the current song (the other one is fading out or idle).
    public var activeDeckIndex: Int { activeIndex }
    /// The current deck's playback rate (1 at normal speed), to map the waveform to song time.
    public var currentDeckRate: Double { Double(deck.effectiveRate) }
    /// Recent loudness of a deck, oldest first, for the mini waveforms.
    public func recentLevels(deck index: Int) -> [Float] { decks[index].levelTap.snapshot().map(\.level) }

    /// Recent loudness with each sample's duration, for drawing the waveform against the beat grid.
    public func waveformHistory(deck index: Int) -> [(level: Float, seconds: Float)] {
        decks[index].levelTap.snapshot().map { ($0.level, $0.seconds) }
    }
    private var player: AudioPlayer { deck.player }
    /// The crossfade in progress: the deck fading out and the task moving the volumes.
    @ObservationIgnored private var fade: (outgoing: Deck, task: Task<Void, Never>)?
    /// The running fade's length in real seconds (for timing the bass trade when the user drives the fader).
    @ObservationIgnored private var fadeLength: TimeInterval = 0
    /// Whether the running mix brought the incoming song in at a matched speed (so it eases back afterwards).
    @ObservationIgnored private var matchedTempo = false
    /// A one-shot Next owns tempo recovery even though Auto Mix stays off.
    @ObservationIgnored private var returnsToSongTempo = false
    /// Eases the pitch fader of the song that came in back to its own tempo.
    @ObservationIgnored private var tempoReturn: Task<Void, Never>?
    @ObservationIgnored private var failedHandoff: (current: Int64, next: Int64)?
    /// Whether a beat-matched mix into the next song is running, and how far through it we are (0...1).
    public private(set) var isMixing = false
    public private(set) var mixProgress: Double = 0
    /// The crossfader between the two decks: 0 is the first deck alone, 1 the second. It follows an
    /// automatic mix, and `setCrossfader` hands it to the user.
    public private(set) var crossfader: Double = 0
    /// A mix the user is driving by hand with the crossfader.
    public private(set) var isManualMix = false
    /// The running crossfade's two songs, for the waveforms (nil when not fading).
    public private(set) var mixDisplay: MixDisplay?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    /// The item we already handed to the engine for gapless playback.
    @ObservationIgnored private var enqueuedNext: PlayableItem?
    /// A requested mix owns the handoff: no stale decoder may crossfade into it or play underneath it.
    @ObservationIgnored private var suppressGaplessEnqueue = false
    /// Decoders of the current and enqueued items. The engine reports transitions by decoder: tracks of one CUE sheet
    /// share a file, so URLs cannot tell them apart.
    @ObservationIgnored private var currentDecoder: ObjectIdentifier?
    @ObservationIgnored private var enqueuedDecoder: ObjectIdentifier?
    @ObservationIgnored private var listenedSeconds: TimeInterval = 0
    @ObservationIgnored private var lastTickTime: TimeInterval = 0

    public convenience init() {
        self.init { player, decoder in try player.play(decoder) }
    }

    init(startAudio: @escaping (AudioPlayer, any PCMDecoding) throws -> Void) {
        self.startAudio = startAudio
        decks = [Deck(index: 0, analyzer: analyzer), Deck(index: 1, analyzer: analyzer)]
        for deck in decks {
            deck.bridge = DelegateBridge(owner: self, deck: deck)
            deck.player.delegate = deck.bridge
            deck.player.mainMixerNode.outputVolume = 0
        }
        crossfader = activeIndex == 0 ? 0 : 1
        applyVolumes()
        deck.tapGate.isOpen = true
    }

    // MARK: - Transport

    // Commands received from the UI or remote control during a large queue read keep their order.
    // An explicit new selection takes precedence over the entire previous session.
    @ObservationIgnored private var restorationCommands: [@MainActor (PlaybackController) -> Void]?

    public func beginQueueRestore() {
        guard queue.current == nil, restorationCommands == nil else { return }
        restorationCommands = []
    }

    public func finishQueueRestore(_ prepared: PlayQueue?, position: TimeInterval? = nil) {
        guard let commands = restorationCommands else { return }
        restorationCommands = nil
        if let prepared { restore(prepared, position: position) }
        for command in commands { command(self) }
    }

    private func deferUntilRestored(_ command: @escaping @MainActor (PlaybackController) -> Void) -> Bool {
        guard restorationCommands != nil else { return false }
        restorationCommands?.append(command)
        return true
    }

    /// `position`: seconds into the first song (a queue taken over from another device), applied once it plays.
    public func play(_ items: [PlayableItem], startAt index: Int = 0, shuffle: Bool = false, position: TimeInterval? = nil) {
        restorationCommands = nil
        completeFade()
        finishCurrentForReporting()
        queue.set(items, startAt: index, shuffle: shuffle)
        pendingStartTime = position.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        startCurrent()
    }

    /// Puts back a saved queue without playing: the current song shows at `position` and starts there on Play.
    public func restore(_ snapshot: PlayQueue.Snapshot, items: [Int64: PlayableItem], position: TimeInterval? = nil) {
        guard state == .stopped, queue.current == nil else { return }
        var prepared = PlayQueue()
        prepared.restore(snapshot, items: items)
        restore(prepared, position: position)
    }

    /// Install a queue already assembled off the main thread. A user's newer selection wins.
    private func restore(_ prepared: PlayQueue, position: TimeInterval? = nil) {
        guard state == .stopped, queue.current == nil else { return }
        queue = prepared
        guard let item = queue.current else { return }
        duration = item.duration
        pendingStartTime = position.flatMap { $0.isFinite && $0 >= 0 && $0 < item.duration ? $0 : nil }
        currentTime = pendingStartTime ?? 0
    }

    public func togglePlayPause() {
        if deferUntilRestored({ $0.togglePlayPause() }) { return }
        if rateChange != nil {
            cancelRateChange()
            return
        }
        switch state {
        case .playing: pause()
        case .paused: resume()
        case .stopped: startCurrent()
        }
    }

    public func pause() {
        if deferUntilRestored({ $0.pause() }) { return }
        if rateChange != nil { cancelRateChange(); return }
        completeFade()
        if player.pause() { state = .paused }
    }

    public func resume() {
        if deferUntilRestored({ $0.resume() }) { return }
        if player.resume() { state = .playing }
    }

    public func stop() {
        if deferUntilRestored({ $0.stop() }) { return }
        cancelRateChange()
        ticker?.cancel()
        completeFade()
        finishCurrentForReporting()
        cancelTempoReturn()
        player.stop()
        state = .stopped
        currentTime = 0
        analyzer.reset()
        for deck in decks { deck.levelTap.reset() }
        ReadAhead.shared.keep([])
    }

    public func next() {
        if deferUntilRestored({ $0.next() }) { return }
        completeFade()
        // Next requests an early handoff without changing the rest of the queue.
        if isAutomixing, queue.nextForSkip != nil {
            mixNextNow()
            // A mix that is waiting for the phrase boundary counts as started: the ticker finishes the job.
            if fade != nil || pendingMixStart != nil { return }
        } else if oneShotNextEnabled, queue.nextForSkip != nil, requestNextMix() {
            return
        }
        pendingMixStart = nil
        finishCurrentForReporting()
        if queue.skipForward() != nil {
            startCurrent()
        } else {
            stop()
        }
    }

    /// iTunes behavior: restart the track if more than 3 s in, otherwise go to the previous one.
    public func previous() {
        if deferUntilRestored({ $0.previous() }) { return }
        completeFade()
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        finishCurrentForReporting()
        queue.skipBackward()
        startCurrent()
    }

    public func jump(toQueueIndex index: Int) {
        if deferUntilRestored({ $0.jump(toQueueIndex: index) }) { return }
        completeFade()
        finishCurrentForReporting()
        if queue.jump(to: index) != nil { startCurrent() }
    }

    public func seek(to time: TimeInterval) {
        if deferUntilRestored({ $0.seek(to: time) }) { return }
        // A restored song not started yet: it will start there.
        if state == .stopped, queue.current != nil {
            pendingStartTime = time
            currentTime = time
            return
        }
        completeFade()
        pendingStartTime = nil
        if player.seek(time: time) {
            currentTime = time
            lastTickTime = time
            deck.levelTap.reset()
        }
    }

    /// Apply a measured or edited grid to queued copies without interrupting the decoder.
    public func updateAnalysis(from item: PlayableItem) {
        let oneShotReplan = (pendingTransition?.oneShot == true || pendingRequestedMix != nil) &&
            (queue.current?.id == item.id || pendingTarget?.id == item.id || pendingRequestedMix?.id == item.id)
        let legacyReplan = pendingTransition?.requested == true && pendingTransition?.oneShot != true &&
            (queue.current?.id == item.id || pendingTarget?.id == item.id)
        if pendingTarget?.id == item.id || (pendingMixStart != nil && queue.current?.id == item.id) || pendingRequestedMix?.id == item.id {
            cancelArmedMix()
        }
        queue.updateMetadata(item)
        if enqueuedNext?.id == item.id { enqueuedNext = item }
        if oneShotReplan {
            _ = requestNextMix()
        } else if legacyReplan {
            mixNextNow()
        }
    }

    #if os(macOS)
    /// Select an output for these two engines only (also used by the loopback verification).
    func routeOutput(to device: OutputDevice) throws {
        for deck in decks { try deck.player.setOutputDeviceID(device.id) }
    }

    /// Routes both decks to `device`, or to the current system default when nil. Returns false and reports a clear
    /// output failure when no default exists or Core Audio rejects the change.
    @discardableResult
    public func selectOutputDevice(_ device: OutputDevice?) -> Bool {
        guard !bitPerfect else {
            lastError = "Turn off bit-perfect to change output."
            return false
        }
        guard let destination = device ?? OutputDevice.systemDefault else {
            let message = "Couldn’t select an output device because macOS has no default output."
            lastError = message
            onOutputFailed?(message)
            return false
        }
        if outputDeviceIDs.allSatisfy({ $0 == destination.id }) {
            updateOutputStatus()
            return true
        }
        let requestedMixWasActive = suppressGaplessEnqueue
        if requestedMixWasActive { completeFade() }
        do {
            try routeOutput(to: destination)
            updateOutputStatus()
            if requestedMixWasActive { refreshEnqueuedNext(force: true) }
            return true
        } catch {
            let message = "Couldn’t route playback to \(destination.name ?? "the selected output device"). \(error.localizedDescription)"
            lastError = message
            onOutputFailed?(message)
            return false
        }
    }

    /// The Core Audio object routed to each deck, for diagnostics and routing tests.
    var outputDeviceIDs: [AudioObjectID] { decks.map { $0.player.outputDeviceID } }
    /// The device whose rate/volume bit-perfect mode captured, for startup-order tests.
    var bitPerfectOriginalDeviceID: AudioObjectID? { originalDeviceVolume?.device.id ?? bitPerfectRateDevice?.id }
    #endif

    public func playNext(_ items: [PlayableItem]) {
        if deferUntilRestored({ $0.playNext(items) }) { return }
        let wasEmpty = queue.current == nil
        queue.playNext(items)
        if wasEmpty { startCurrent() } else { refreshEnqueuedNext() }
    }

    public func playLater(_ items: [PlayableItem]) {
        if deferUntilRestored({ $0.playLater(items) }) { return }
        let wasEmpty = queue.current == nil
        queue.playLater(items)
        if wasEmpty { startCurrent() } else { refreshEnqueuedNext() }
    }

    /// Removes everything waiting in Up Next; the song playing stays.
    public func clearUpNext() {
        if deferUntilRestored({ $0.clearUpNext() }) { return }
        queue.removeUpcoming()
        refreshEnqueuedNext(force: true)
    }

    public func removeFromQueue(at index: Int) {
        if deferUntilRestored({ $0.removeFromQueue(at: index) }) { return }
        queue.remove(at: index)
        refreshEnqueuedNext()
    }

    public func moveInQueue(fromOffsets source: IndexSet, toOffset destination: Int) {
        if deferUntilRestored({ $0.moveInQueue(fromOffsets: source, toOffset: destination) }) { return }
        queue.move(fromOffsets: source, toOffset: destination)
        refreshEnqueuedNext()
    }

    public func setShuffle(_ enabled: Bool) {
        if deferUntilRestored({ $0.setShuffle(enabled) }) { return }
        queue.setShuffle(enabled)
        refreshEnqueuedNext()
    }

    // MARK: - Internals

    private func cancelRateChange() {
        rateChange?.cancel()
        rateChange = nil
    }

    private func clearRequestedMixState(resumeGapless: Bool = false) {
        let wasSuppressed = suppressGaplessEnqueue
        pendingRequestedMix = nil
        requestedMixWait?.cancel()
        requestedMixWait = nil
        suppressGaplessEnqueue = false
        returnsToSongTempo = false
        if resumeGapless, wasSuppressed { enqueueNextForGapless() }
    }

    @discardableResult
    func scheduleDeviceChange(_ operation: @escaping @MainActor () async -> Bool) -> Task<Bool, Never> {
        deviceChangeID &+= 1
        let id = deviceChangeID
        let previous = deviceChange
        let task = Task { [weak self] in
            _ = await previous?.value
            let success = await operation()
            if self?.deviceChangeID == id { self?.deviceChange = nil }
            return success
        }
        deviceChange = task
        return task
    }

    private func suspendForDevice(_ item: PlayableItem) {
        cancelArmedMix()
        clearRequestedMixState()
        ticker?.cancel()
        state = .stopped
        currentDecoder = nil
        enqueuedDecoder = nil
        enqueuedNext = nil
        player.stop()
        currentTime = pendingStartTime ?? 0
        duration = item.duration
    }

    private func startCurrent() {
        cancelTempoReturn()
        cancelArmedMix()
        clearRequestedMixState()
        failedHandoff = nil
        cancelRateChange()
        lastError = nil
        guard let first = queue.currentIndex, let requested = queue.current else { stop(); return }
        if let deviceChange {
            suspendForDevice(requested)
            rateChange = Task { [weak self] in
                _ = await deviceChange.value
                guard let self, !Task.isCancelled else { return }
                self.rateChange = nil
                guard let current = self.queue.current, current.id == requested.id, current.url == requested.url else { return }
                self.startCurrent()
            }
            return
        }
        // Do not walk an offline volume or recurse through a repeating queue.
        let attempts = min(3, queue.items.count)
        for attempt in 1...attempts {
            guard let item = queue.current else { stop(); return }
            let decoder: any PCMDecoding
            do {
                decoder = try Self.makeDecoder(for: item)
                if !decoder.isOpen { try decoder.open() }
            } catch {
                lastError = "\(item.title): \(error.localizedDescription)"
                onItemFailed?(item)
                pendingStartTime = nil
                guard attempt < attempts, queue.skipForward() != nil, queue.currentIndex != first else {
                    stopAfterFailure(item)
                    return
                }
                continue
            }
            if bitPerfect, prepareDevice(for: decoder, item: item) { return }
            startPrepared(decoder, item: item)
            return
        }
    }

    private func startPrepared(_ decoder: any PCMDecoding, item: PlayableItem) {
        do {
            deck.setGain(gain(for: item))
            deck.setMatchRate(nil)
            // A song starts on its first kick, not in an intro that has none. A position asked for wins.
            if cueAtFirstKick, pendingStartTime == nil, let firstKick = validKick(for: item) {
                pendingStartTime = firstKick
            }
            // A song taken over from another device starts where it was: the decoder is moved there before it plays,
            // rather than playing from the start and jumping (a click, then a retry every tick until the engine seeks).
            remainingSeekRetries = 4
            let startedAt = Self.seekBeforePlaying(decoder, to: pendingStartTime)
            try startAudio(player, decoder)
            currentDecoder = ObjectIdentifier(decoder)
            enqueuedNext = nil
            enqueuedDecoder = nil
            state = .playing
            lastError = nil
            pendingMixStart = nil
            crossfader = activeIndex == 0 ? 0 : 1
            applyVolumes()
            beginItem(item)
            if let startedAt {
                pendingStartTime = nil
                currentTime = startedAt
                lastTickTime = startedAt
            }
            enqueueNextForGapless()
            startTicker()
            applyPendingStart()
            updateOutputStatus()
        } catch {
            outputFailed(item, reason: error.localizedDescription)
        }
    }

    private func outputFailed(_ item: PlayableItem, reason: String) {
        let destination = device?.name ?? "the audio output"
        let message = "Couldn’t start playback on \(destination). Check the output device and press Play to retry. \(reason)"
        stopAfterFailure(item)
        lastError = message
        onOutputFailed?(message)
    }

    private func stopAfterFailure(_ item: PlayableItem) {
        suspendForDevice(item)
        analyzer.reset()
        deck.levelTap.reset()
        ReadAhead.shared.keep([])
    }

    private func beginItem(_ item: PlayableItem) {
        currentTime = 0
        lastTickTime = 0
        listenedSeconds = 0
        duration = item.duration
        onItemStarted?(item)
    }

    private func finishCurrentForReporting() {
        // Another song was picked: a restored position no longer applies.
        pendingStartTime = nil
        guard let item = queue.current, state != .stopped else { return }
        onItemFinished?(item, listenedSeconds)
        listenedSeconds = 0
    }

    func enqueueNextForGapless() {
        // A requested mix owns both decks until it finishes. ReadAhead callbacks can arrive after the request.
        guard !suppressGaplessEnqueue, enqueuedNext == nil else { return }
        // Only the songs playing and next stay read into memory (see ReadAhead).
        let readAhead = ReadAhead.shared
        readAhead.keep(Set([queue.current?.url, queue.nextForAutoAdvance?.url].compactMap { $0 }))
        guard !stopsAfterCurrentItem, let next = queue.nextForAutoAdvance else { return }
        // The next song is read into memory first, then handed to the engine (or to the crossfade), so it plays
        // without touching the disk. Songs are far longer than reading one takes.
        guard readAhead.isReady(next.url) else {
            readAhead.load(next.url) { [weak self] in
                // Identity, not equality: analysis may have refreshed the item's metadata while the read ran.
                guard let self, self.state != .stopped, self.enqueuedNext == nil,
                      self.queue.nextForAutoAdvance?.hasSameIdentity(as: next) == true else { return }
                self.enqueueNextForGapless()
            }
            return
        }
        // A crossfade starts the next song on the other deck instead.
        guard !shouldCrossfade(to: next) else { return }
        do {
            let decoder = try Self.makeDecoder(for: next)
            // Bit-perfect: a song at another rate waits for the device to switch (a short gap), so it is not enqueued.
            if bitPerfect {
                if !decoder.isOpen { try decoder.open() }
                guard abs(decoder.processingFormat.sampleRate - (device?.sampleRate ?? 0)) < 1 else { return }
            }
            if cueAtFirstKick { _ = Self.seekBeforePlaying(decoder, to: validKick(for: next)) }
            try player.enqueue(decoder)
            enqueuedNext = next
            enqueuedDecoder = ObjectIdentifier(decoder)
        } catch {
            enqueuedNext = nil
            enqueuedDecoder = nil
        }
    }

    /// A decoder for the whole file, or for a CUE track only its region (sample accurate, so consecutive tracks of one
    /// file play gaplessly; the engine then reports time and duration relative to the track).
    /// Moves a decoder to `time` before it plays; returns the time when it could.
    static func seekBeforePlaying(_ decoder: any PCMDecoding, to time: TimeInterval?) -> TimeInterval? {
        guard let time, time.isFinite, time >= 0 else { return nil }
        if time == 0 { return 0 }
        do {
            if !decoder.isOpen { try decoder.open() }
            let rate = decoder.processingFormat.sampleRate
            guard decoder.supportsSeeking, rate > 0 else { return nil }
            let frame = AVAudioFramePosition((time * rate).rounded())
            guard frame < decoder.length else { return nil }
            try decoder.seek(to: frame)
            return time
        } catch {
            return nil
        }
    }

    /// Reads from memory when the song was read ahead, otherwise from the disk.
    static func makeDecoder(for item: PlayableItem) throws -> any PCMDecoding {
        let inMemory = try ReadAhead.shared.decoder(for: item.url)
        if let start = item.startTime, let rate = item.sampleRate, rate > 0 {
            let startFrame = AVAudioFramePosition((start * rate).rounded())
            let length = item.endTime.map { AVAudioFramePosition((($0 - start) * rate).rounded()) } ?? -1
            if let inMemory { return try AudioRegionDecoder(decoder: inMemory, startFrame: startFrame, frameLength: length) }
            return try AudioRegionDecoder(url: item.url, startFrame: startFrame, frameLength: length)
        }
        return try inMemory ?? AudioDecoder(url: item.url)
    }

    /// Queue order (or crossfade setting) changed: drop what the engine had pre-loaded and enqueue the new next item.
    private func refreshEnqueuedNext(force: Bool = false) {
        if let pendingTarget {
            if !force, pendingTarget == queue.nextForSkip { return }
            cancelArmedMix()
        }
        failedHandoff = nil
        guard state != .stopped, force || queue.nextForAutoAdvance != enqueuedNext else { return }
        player.clearQueue()
        enqueuedNext = nil
        enqueuedDecoder = nil
        enqueueNextForGapless()
    }

    /// The position at `date`, moved on from the last update (every 250 ms) at the playing speed: for views that
    /// follow the song closely, such as synced lyrics.
    public func estimatedTime(at date: Date) -> TimeInterval {
        guard state == .playing, pendingStartTime == nil else { return currentTime }
        let elapsed = min(max(date.timeIntervalSince(currentTimeUpdatedAt), 0), 0.5)
        return min(currentTime + elapsed * currentDeckRate, max(duration, currentTime))
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                self?.tick()
            }
        }
    }

    /// Moves a restored song to its saved position. The engine only seeks once the decoder is playing, so this is
    /// retried from the ticker until it succeeds.
    private func applyPendingStart() {
        guard let start = pendingStartTime, state == .playing else { return }
        if start <= 0 || player.seek(time: start) {
            pendingStartTime = nil
            currentTime = max(start, 0)
            lastTickTime = currentTime
        } else {
            remainingSeekRetries -= 1
            if remainingSeekRetries <= 0 { pendingStartTime = nil }
        }
    }

    private func tick() {
        guard state == .playing else { return }
        if pendingStartTime != nil {
            applyPendingStart()
            return
        }
        if let rendered = player.currentTime {
            // The chain delay is in output time; at another speed it covers more (or less) of the song.
            let time = max(rendered - deck.latency * Double(deck.effectiveRate), 0)
            let delta = time - lastTickTime
            // Only count forward progress at roughly real-time speed (ignores seeks).
            if delta > 0, delta < 1 { listenedSeconds += delta }
            lastTickTime = time
            currentTime = time
        }
        if let total = player.totalTime, total > 0 { duration = total }
        startCrossfadeIfDue()
        applyVolumes()
    }

    /// Puts the volume on both decks through the crossfader: the fader's side at full level, the other
    /// deck silent, and both on equal-power curves while a mix runs. Every volume change comes through
    /// here, and the ticker re-checks it, so no path can leave the output at a stale level.
    private func applyVolumes() {
        // A device-controlled bit-perfect output keeps the decks at unity; otherwise volume is digital.
        let level = usesDeviceVolume ? 1 : volume
        let gains = crossfadeCurve.gains(at: crossfader)
        decks[0].player.mainMixerNode.outputVolume = level * gains.outgoing
        decks[1].player.mainMixerNode.outputVolume = level * gains.incoming
    }

    /// The output level of each deck, for tests and diagnostics.
    /// Last processing node on each deck, immediately upstream of the crossfade mixer.
    func preFaderOutput(deck index: Int) -> AVAudioNode { decks[index].equalizer.node }

    var deckOutputVolumes: [Float] { decks.map { $0.player.mainMixerNode.outputVolume } }
    /// Each deck's normalization gain in dB (0: none), for tests and diagnostics.
    var deckGains: [Float] {
        decks.map { deck in deck.gainNode.bypass ? 0 : deck.gainNode.globalGain }
    }
    /// Whether each deck's bass-swap filters are engaged (low-pass, high-pass), for tests and diagnostics.
    var deckFadeFilters: [(lowPass: Bool, highPass: Bool)] {
        decks.map { deck in (deck.fadeEQ.bands[0].bypass == false, deck.fadeEQ.bands[1].bypass == false) }
    }
    /// Each deck's bass-swap filter frequencies (low-pass, high-pass), for tests and diagnostics.
    var deckFadeFilterFrequencies: [(lowPass: Float, highPass: Float)] {
        decks.map { deck in (deck.fadeEQ.bands[0].frequency, deck.fadeEQ.bands[1].frequency) }
    }
    /// The playback speed of each deck, for tests and diagnostics.
    var deckPitchCorrections: [Float] { decks.map { $0.timePitch.bypass ? 0 : $0.timePitch.pitch } }
    /// Where each deck's pitch fader stands (1: off), for tests and diagnostics.
    var deckMatchRates: [Float] { decks.map { $0.matchRate } }
    /// Which deck is playing, for tests.
    var currentDeckIndex: Int { activeIndex }
    /// Gapless handoff state, for regression tests and diagnostics.
    var hasEnqueuedNext: Bool { enqueuedNext != nil }
    var enqueuedNextItem: PlayableItem? { enqueuedNext }
    var isGaplessEnqueueSuppressed: Bool { suppressGaplessEnqueue }

    /// A handoff shares the audible deck clock, including any ongoing tempo recovery.
    private var effectiveTempo: Double { (queue.current?.bpm ?? 0) * currentDeckRate }

    /// The speed the next song must play at to sit on the current tempo, or nil when it cannot be matched within
    /// the stretch limit (then it plays at its own speed and the set takes its tempo from it).
    private func matchRate(for next: PlayableItem, requested: Bool = false) -> Double? {
        guard !bitPerfect, requested || beatmatchEnabled,
              next.gridLocked == true || (next.gridStability != "drifting" && next.gridStability != "insufficient"),
              let incoming = next.bpm, incoming.isFinite, incoming > 0 else { return nil }
        if requested || isAutomixing, queue.current?.usesBarGrid != true || !next.usesBarGrid { return nil }
        let outgoing = effectiveTempo
        guard outgoing > 0 else { return nil }
        let targetAtBaseRate = outgoing / Double(rate)
        // Explicit Next never guesses an octave: both numbered bar grids must describe the same clock.
        let sourceBPM = requested ? incoming : (isAutomixing ? incoming : MixPlanner.octaveAdjusted(incoming, nearest: targetAtBaseRate))
        let raw = targetAtBaseRate / sourceBPM
        guard raw >= 1 - MixPlanner.maxStretch, raw <= 1 + MixPlanner.maxStretch else { return nil }
        return raw
    }

    /// What the tempo match does to the incoming song's pitch: key lock keeps it, otherwise it follows the speed.
    private var pitchMode: PitchMode { keyLockEnabled ? .keyLock : .turntable }

    /// Moves the crossfader by hand. Dragging it away from the playing deck starts the next song so there
    /// is something to blend into; dragging it during an automatic mix takes the mix over; and bringing it
    /// fully onto the incoming deck ends the mix.
    public func setCrossfader(_ position: Double) {
        guard !bitPerfect else { return }
        let clamped = min(max(position, 0), 1)
        if fade == nil {
            let playingSide: Double = activeIndex == 0 ? 0 : 1
            guard abs(clamped - playingSide) > 0.001 else {
                crossfader = playingSide
                applyVolumes()
                return
            }
            startManualMix()
            guard fade != nil else { return }
        } else if !isManualMix {
            // The user grabs the fader mid-mix: the automation stops and the user drives.
            fade?.task.cancel()
            isManualMix = true
        }
        crossfader = clamped
        let fromSide: Double = fade?.outgoing.index == 0 ? 0 : 1
        mixProgress = fromSide == 0 ? clamped : 1 - clamped
        if bassSwapEnabled {
            // The trade is squeezed into a short window around the midpoint, not spread over the whole fade.
            let cutoffs = BassSwap.cutoffs(progress: BassSwapTiming.progress(at: mixProgress, fadeLength: fadeLength))
            fade?.outgoing.setFadeFilters(lowPass: cutoffs.outgoingLowPass, highPass: nil)
            deck.setFadeFilters(lowPass: nil, highPass: cutoffs.incomingHighPass)
        }
        applyVolumes()
        if abs(clamped - (activeIndex == 0 ? 0 : 1)) < 0.001 { completeFade(resumeGapless: true) }
    }

    /// Starts the next song on the other deck, beat-matched, and leaves the blend to the crossfader.
    private func startManualMix() {
        guard fade == nil, state == .playing, !bitPerfect,
              let next = queue.nextForAutoAdvance, canMix(to: next),
              let decoder = try? Self.makeDecoder(for: next) else { return }
        let ratio = matchRate(for: next)
        let incomingStart = (ratio != nil ? verifiedEntry(for: next, preferPhrase: true, match: ratio)?.cue : nil) ?? plainCue(for: next)
        let startedAt = Self.seekBeforePlaying(decoder, to: incomingStart)
        beginCrossfade(next: next, outgoing: deck, incoming: decks[1 - activeIndex], decoder: decoder,
                       length: 30, incomingStart: startedAt ?? 0,
                       usePhase: startedAt != nil, tempoRatio: ratio, manual: true)
    }

    // MARK: - Crossfade

    /// Whether the move to `next` fades (rather than following gaplessly).
    private func shouldCrossfade(to next: PlayableItem) -> Bool {
        (isAutomixing || crossfadeDuration > 0) && canMix(to: next)
    }

    /// Whether two songs can be mixed at all (the explicit Mix command does not need crossfade enabled).
    private func canMix(to next: PlayableItem, requested: Bool = false) -> Bool {
        guard !bitPerfect, let current = queue.current, next != current else { return false }
        if let failedHandoff, failedHandoff == (current.id, next.id) { return false }
        // Natural handoffs keep the same-album gapless rule; an explicit Next may mix those tracks.
        if crossfadeSkipsSameAlbum, !isAutomixing, !requested, let album = current.albumKey, album == next.albumKey { return false }
        return true
    }

    /// A measured beat grid for an item. A BPM tag has no phase, so it cannot align two songs by itself.
    private static func grid(for item: PlayableItem) -> BeatGrid? {
        item.measuredGrid
    }

    private func validKick(for item: PlayableItem) -> Double? {
        guard let kick = item.firstKick, kick.isFinite, kick >= 0, kick < item.duration else { return nil }
        return kick
    }

    private func plainCue(for item: PlayableItem) -> Double {
        (isAutomixing || cueAtFirstKick) ? validKick(for: item) ?? 0 : 0
    }

    private func verifiedEntry(for next: PlayableItem, preferPhrase: Bool, match: Double?, requested: Bool = false) -> PlayableItem.MixOpening? {
        guard let match, let current = queue.current, (requested || current.verifiesTrackTiming), next.usesBarGrid,
              let outgoing = current.measuredGrid, let incoming = next.measuredGrid,
              outgoing.beatsPerBar == incoming.beatsPerBar else { return nil }
        // Octave compatibility alone cannot establish a shared bar clock.
        let outgoingPeriod = outgoing.secondsPerBeat / currentDeckRate
        let incomingPeriod = incoming.secondsPerBeat / (Double(rate) * match)
        let span = Double(OpeningVerification.bars * incoming.beatsPerBar - 1)
        guard abs(outgoingPeriod - incomingPeriod) * span <= 0.001 else { return nil }
        return next.verifiedOpening(cueAtFirstKick: isAutomixing || cueAtFirstKick, preferPhrase: preferPhrase && current.usesPhraseGrid)
    }

    /// Next takes the first safe bar. A natural handoff can wait for a full phrase.
    public func mixNextNow() {
        if deferUntilRestored({ $0.mixNextNow() }) { return }
        if isAutomixing, fade != nil { completeFade() }
        guard fade == nil, pendingMixStart == nil, !stopsAfterCurrentItem, state == .playing,
              let next = queue.nextForSkip, canMix(to: next),
              duration - currentTime > 1 else { return }
        let now = estimatedTime(at: .now)
        let match = matchRate(for: next)
        if let match, let current = queue.current, let grid = current.measuredGrid {
            let earliest = now + 0.45 * currentDeckRate
            let phrase = grid.phraseBoundary(atOrAfter: earliest)
            let bar = grid.barBoundary(atOrAfter: earliest)
            let preferPhrase = isAutomixing ? abs(phrase - bar) < 0.00002 : phrase - earliest <= 8
            if let entry = verifiedEntry(for: next, preferPhrase: preferPhrase, match: match) {
                let start = entry.phrase ? phrase : bar
                let relative = Double(rate) * match / currentDeckRate
                let desired = isAutomixing ? 4 * grid.secondsPerBar : manualLength
                let available = min(entry.durationLimit / relative, duration - start - 0.05)
                let length = min(desired, available)
                // Even a quick handoff needs enough independent beats to establish drift.
                let evidence = min(available, max(length, 8 * grid.secondsPerBar))
                if length >= 0.5, let corrected = current.correctedDepartureRate(at: start, length: evidence, into: entry,
                        outgoingRate: currentDeckRate, incomingRate: Double(rate) * match) {
                    launch(PlannedTransition(outgoingStart: start, incomingStart: entry.cue, tempoRatio: corrected / currentDeckRate,
                                             length: length, phaseAligned: true, phraseAligned: entry.phrase, requested: true), next: next)
                    return
                }
            }
        }
        launch(timedTransition(to: next, at: now, early: true), next: next)
    }

    /// A one-shot Next request. Auto Mix and the public legacy Mix command never come through here.
    @discardableResult
    private func requestNextMix() -> Bool {
        if deferUntilRestored({ _ = $0.requestNextMix() }) { return false }
        guard state == .playing, fade == nil, pendingMixStart == nil, !stopsAfterCurrentItem,
              let next = queue.nextForSkip, duration - currentTime > 1 else { return false }
        onWillStartMix?()
        // The callback may disable bit-perfect and schedule a device-rate restore. Re-check after it runs.
        guard state == .playing, fade == nil, queue.nextForSkip == next,
              canMix(to: next, requested: true), duration - currentTime > 1 else { return false }
        suppressGaplessEnqueue = true
        player.clearQueue()
        enqueuedNext = nil
        enqueuedDecoder = nil
        pendingRequestedMix = next
        if let deviceChange {
            requestedMixWait?.cancel()
            requestedMixWait = Task { [weak self] in
                _ = await deviceChange.value
                guard let self, !Task.isCancelled, self.pendingRequestedMix?.id == next.id else { return }
                self.requestedMixWait = nil
                self.pendingRequestedMix = nil
                guard let latest = self.queue.nextForSkip, latest.id == next.id else {
                    self.clearRequestedMixState(resumeGapless: true)
                    return
                }
                _ = self.startRequestedMix(for: latest)
            }
            return true
        }
        pendingRequestedMix = nil
        return startRequestedMix(for: next)
    }

    private func startRequestedMix(for next: PlayableItem) -> Bool {
        guard state == .playing, fade == nil, armedMix == nil, pendingMixStart == nil,
              queue.nextForSkip == next, canMix(to: next, requested: true) else {
            clearRequestedMixState(resumeGapless: true)
            return false
        }
        let plan = plannedNextTransition(to: next, at: estimatedTime(at: .now))
        guard plan.length > 0 else {
            clearRequestedMixState(resumeGapless: true)
            return false
        }
        launch(plan, next: next)
        // An armed handoff counts as started: it owns the idle deck until it commits or aborts.
        return isMixing || pendingMixStart != nil || armedMix != nil
    }

    /// Exact selected-bar planning for an explicit Next, independent of transport and decoder startup.
    func plannedNextTransition(to next: PlayableItem, at time: TimeInterval) -> PlannedTransition {
        let now = max(0, time)
        let match = matchRate(for: next, requested: true)
        if let match, let current = queue.current, let grid = current.measuredGrid {
            let earliest = now + 0.45 * currentDeckRate
            let bar = grid.barBoundary(atOrAfter: earliest)
            let phrase = grid.phraseBoundary(atOrAfter: earliest)
            // Next stays responsive: wait for a phrase only when it is at most one bar away.
            let preferPhrase = phrase <= bar + grid.secondsPerBar + 0.00002
            if let entry = verifiedEntry(for: next, preferPhrase: preferPhrase, match: match, requested: true) {
                let start = entry.phrase ? phrase : bar
                let relative = Double(rate) * match / currentDeckRate
                let desired = Double(nextTransitionBars) * grid.secondsPerBar
                let available = min(entry.durationLimit / relative, duration - start - 0.05)
                let length = min(desired, available)
                let evidence = min(available, max(length, 8 * grid.secondsPerBar))
                if length >= 0.5, let corrected = current.correctedDepartureRate(at: start, length: evidence, into: entry,
                        outgoingRate: currentDeckRate, incomingRate: Double(rate) * match) {
                    return PlannedTransition(outgoingStart: start, incomingStart: entry.cue, tempoRatio: corrected / currentDeckRate,
                                             length: length, phaseAligned: true, phraseAligned: entry.phrase,
                                             requested: true, oneShot: true)
                }
            }
        }
        // Even a timed handoff is a one-shot request: it is not committed until the incoming deck renders.
        var timed = timedTransition(to: next, at: now, early: true, requested: true)
        timed.oneShot = true
        return timed
    }

    private var manualLength: Double { crossfadeDuration > 0 ? crossfadeDuration : 30 }

    private var musicalEnd: Double {
        guard let current = queue.current, current.usesBarGrid, let grid = current.measuredGrid,
              let kick = current.lastKick, kick.isFinite, kick > 0, kick < duration,
              duration - kick <= min(grid.secondsPerPhrase, duration / 2) else { return duration }
        return min(duration, kick + grid.secondsPerBeat)
    }

    /// A big tempo change gets an echo at the outgoing beat. With uncertain
    /// timing neither deck is stretched and a short, dry blend keeps playing.
    private func timedTransition(to next: PlayableItem, at time: Double, early: Bool,
                                   requested: Bool = false) -> PlannedTransition {
        let cue = plainCue(for: next)
        if requested {
            // No trustworthy shared grid: keep both songs at their own tempo and skip rhythmic effects.
            let gridBar = queue.current?.measuredGrid?.secondsPerBar
            let taggedBar = queue.current.flatMap { item -> Double? in
                guard let bpm = item.bpm, bpm.isFinite, bpm > 0 else { return nil }
                return 60 / bpm * Double(item.beatsPerBar ?? 4)
            }
            let secondsPerBar = gridBar ?? taggedBar ?? 2
            let desired = Double(nextTransitionBars) * secondsPerBar
            let remaining = max(0, duration - max(0, time))
            let incoming = max(0, next.duration - cue)
            let length = min(desired, remaining, incoming)
            return PlannedTransition(outgoingStart: max(0, time), incomingStart: cue, tempoRatio: 1,
                                     length: length, phaseAligned: false, phraseAligned: false,
                                     requested: true, oneShot: true)
        }
        let needsGrid = isAutomixing || (beatmatchEnabled && next.measuredGrid != nil)
        let match = early && !needsGrid ? matchRate(for: next) : nil
        let relative = Double(rate) * (match ?? 1) / currentDeckRate
        var delay: Double?
        var desired = needsGrid ? min(4, manualLength) : manualLength
        if isAutomixing {
            desired = early ? 2 : 4
            if let current = queue.current, current.usesBarGrid, next.usesBarGrid,
               let outgoing = current.measuredGrid, let incoming = next.measuredGrid,
               abs(effectiveTempo / Double(rate) / incoming.bpm - 1) > MixPlanner.maxStretch {
                let beat = outgoing.secondsPerBeat
                delay = min(0.45, max(0.12, beat / currentDeckRate / 2))
                desired = min(3, max(1.2, beat * 4))
            }
        }
        // A missing kick says nothing about vocals, pads or other audible
        // material in the outro. Timed blends follow the file's real end.
        let end = duration
        let remaining = max(0, duration - time)
        let intro = next.duration > cue ? (next.duration - cue) / relative : 2 * desired
        let length = min(desired, early ? remaining : end / 2, intro / 2)
        return PlannedTransition(outgoingStart: early ? time : max(0, end - length), incomingStart: cue,
                                 tempoRatio: relative, length: length, phaseAligned: false,
                                 phraseAligned: false, echoDelay: delay, requested: early)
    }

    /// End-of-track timing, shared by the scheduler and the dashboard.
    public struct PlannedTransition: Sendable, Equatable {
        public let outgoingStart: Double
        public let incomingStart: Double
        public let tempoRatio: Double
        public let length: Double
        public let phaseAligned: Bool
        public let phraseAligned: Bool
        public var echoDelay: TimeInterval? = nil
        fileprivate var requested = false
        fileprivate var oneShot = false
    }

    public func plannedTransition(at time: Double) -> PlannedTransition? {
        if let pendingTransition { return pendingTransition }
        guard !stopsAfterCurrentItem, duration > 0, let next = queue.nextForAutoAdvance,
              shouldCrossfade(to: next) else { return nil }
        let match = matchRate(for: next)
        let relative = Double(rate) * (match ?? 1) / currentDeckRate
        if let entry = verifiedEntry(for: next, preferPhrase: true, match: match), let current = queue.current,
           let outgoing = current.measuredGrid, let incoming = next.measuredGrid {
            let permittedBars = next.gridLocked == true ? mixPhraseBars : min(16, mixPhraseBars)
            let bars = MixPlanner.phraseBars(for: outgoing, preferred: permittedBars)
            let end = musicalEnd
            // Leave room for the song itself, including short tracks whose
            // entire duration fits into a single phrase.
            let earliest = isAutomixing ? max(time, end / 2) : time
            let candidate: (start: Double, length: Double)
            if entry.phrase {
                let phrase = MixPlanner.planPhrase(outgoing: outgoing, incoming: incoming, at: earliest,
                                                   duration: end, phraseBars: bars, pitchMode: pitchMode)
                    ?? MixPlanner.planFinalPhrase(outgoing: outgoing, incoming: incoming, at: earliest,
                                                  duration: end, crossfade: isAutomixing ? 8 * outgoing.secondsPerBar : crossfadeDuration, pitchMode: pitchMode)
                candidate = (phrase.crossfadeStart, phrase.crossfadeDuration)
            } else {
                let lastBar = outgoing.barIndex(at: end)
                let start = outgoing.barTime(max(outgoing.barIndex(atOrAfter: earliest), lastBar - max(1, permittedBars)))
                candidate = (start, outgoing.barTime(lastBar) - start)
            }
            let length = min(candidate.length, entry.durationLimit / relative)
            let onBar = abs(outgoing.barBoundary(atOrAfter: candidate.start - 0.00001) - candidate.start) < 0.00002
            if onBar, length >= 0.5 {
                // Sparse closing bars may have no kick. Look back by up to one planned
                // overlap, retaining the bar or phrase boundary used by the incoming deck.
                let stride = entry.phrase ? outgoing.secondsPerPhrase : outgoing.secondsPerBar
                let steps = min(16, Int(length / stride))
                for step in 0...steps {
                    let start = candidate.start - Double(step) * stride
                    guard start >= 0, start >= earliest - 0.00001 else { break }
                    if let corrected = current.correctedDepartureRate(at: start, length: length, into: entry,
                                                 outgoingRate: currentDeckRate, incomingRate: relative * currentDeckRate) {
                        let onPhrase = abs(outgoing.phraseBoundary(atOrAfter: start - 0.00001) - start) < 0.00002
                        return PlannedTransition(outgoingStart: start, incomingStart: entry.cue, tempoRatio: corrected / currentDeckRate,
                                                 length: length, phaseAligned: true, phraseAligned: entry.phrase && onPhrase)
                    }
                }
            }
        }
        return timedTransition(to: next, at: time, early: false)
    }

    private func startCrossfadeIfDue() {
        guard fade == nil, armedMix == nil, state == .playing,
              let next = upcomingMixItem, let plan = plannedTransition(at: currentTime) else { return }
        let lead = plan.phaseAligned ? Self.prepareLead * currentDeckRate : 0
        guard currentTime >= plan.outgoingStart - lead else { return }
        launch(plan, next: next)
    }

    private func launch(_ plan: PlannedTransition, next: PlayableItem) {
        guard plan.length > 0 else { return }
        if plan.phaseAligned {
            pendingTarget = next
            pendingTransition = plan
            pendingMixStart = plan.outgoingStart
            if currentTime < plan.outgoingStart - Self.prepareLead * currentDeckRate { return }
        }
        do {
            let decoder = try Self.makeDecoder(for: next)
            let startedAt = Self.seekBeforePlaying(decoder, to: plan.incomingStart)
            let ratio = plan.tempoRatio * currentDeckRate / Double(rate)
            let matched = plan.phaseAligned || (!isAutomixing && abs(ratio - 1) > 0.000001)
            beginCrossfade(next: next, outgoing: deck, incoming: decks[1 - activeIndex], decoder: decoder,
                           length: plan.length, incomingStart: startedAt ?? 0, usePhase: startedAt != nil,
                           tempoRatio: matched ? ratio : nil, boundary: plan.phaseAligned ? plan.outgoingStart : nil,
                           phrase: plan.phraseAligned, echoDelay: plan.echoDelay, oneShot: plan.oneShot)
        } catch {
            handoffFailed(next, error: error)
        }
    }

    private func handoffFailed(_ next: PlayableItem, error: Error) {
        let wasRequested = suppressGaplessEnqueue
        cancelArmedMix()
        if let current = queue.current { failedHandoff = (current.id, next.id) }
        lastError = error.localizedDescription
        if wasRequested { enqueueNextForGapless() }
    }

    /// Both Next and automatic transitions use the same device-clock launch.
    private func beginCrossfade(next: PlayableItem, outgoing: Deck, incoming: Deck,
                                decoder: any PCMDecoding, length: TimeInterval,
                                incomingStart: TimeInterval, usePhase: Bool, tempoRatio: Double?,
                                manual: Bool = false, boundary: Double? = nil, phrase: Bool = false,
                                echoDelay: TimeInterval? = nil, oneShot: Bool = false) {
        // Put a prepared, silent deck on the same device clock as the outgoing audio.
        let outgoingRate = Double(outgoing.effectiveRate)
        incoming.setMatchRate(tempoRatio.map(Float.init))
        incoming.player.mainMixerNode.outputVolume = 0
        incoming.setGain(gain(for: next))
        let proposedHost = boundary.flatMap { usePhase ? outgoing.player.hostTime(forSongTime: $0) : nil } ?? 0
        let host = proposedHost > mach_absolute_time() ? proposedHost : 0
        // Hold the idle deck while its decoder configures the graph for the file's
        // rate. Its actual processing latency becomes available only after play().
        incoming.player.scheduledRenderHostTime = host == 0 ? 0 : host + AVAudioTime.hostTime(forSeconds: 1)
        NSLog("Groovelight: decks - outgoing at %.2f BPM (fader %.4f), incoming at %.2f BPM (fader %.4f), overlap %.1f s",
              (queue.current?.bpm ?? 0) * Double(outgoing.effectiveRate), outgoing.matchRate,
              (next.bpm ?? 0) * Double(incoming.effectiveRate), incoming.matchRate, length)
        do {
            try incoming.player.play(decoder)
        } catch {
            outgoing.setFadeFilters(lowPass: nil, highPass: nil)
            incoming.setFadeFilters(lowPass: nil, highPass: nil)
            incoming.player.scheduledRenderHostTime = 0
            handoffFailed(next, error: error)
            return
        }
        let scheduled = host != 0 && usePhase && boundary != nil
        let plannedDisplay = MixDisplay(outgoingGrid: queue.current?.measuredGrid, incomingGrid: next.measuredGrid,
                                 outgoingStart: scheduled ? (boundary ?? currentTime) : currentTime, incomingStart: incomingStart,
                                 tempoRatio: Double(incoming.effectiveRate) / outgoingRate,
                                 startedAt: .now, length: length, phaseAligned: false, echoDelay: echoDelay, scheduledHostTime: host, rate: outgoingRate)
        let commit = { [weak self] (sourceHost: UInt64, audibleStart: Date) in
            guard let self else { return }
            self.armedMix = nil
            self.armedItem = nil
            self.pendingMixStart = nil
            self.pendingTransition = nil
            self.pendingTarget = nil
            guard self.state == .playing, self.queue.nextForSkip == next else {
                incoming.player.stop()
                if oneShot { self.clearRequestedMixState() }
                return
            }
            var display = plannedDisplay
            display.startedAt = audibleStart
            var matched = tempoRatio != nil
            if sourceHost != 0 {
                let arrived = incoming.player.firstRenderedHostTime
                let offset = arrived >= sourceHost ? arrived - sourceHost : sourceHost - arrived
                if arrived > 0 {
                    let error = AVAudioTime.seconds(forHostTime: offset)
                    display.renderStartError = arrived >= sourceHost ? error : -error
                    display.phaseAligned = error <= 0.001
                }
                display.phraseAligned = display.phaseAligned && phrase
            }
            if boundary != nil && !display.phaseAligned {
                let observed = incoming.player.firstRenderedHostTime
                if sourceHost > 0, observed > 0 {
                    let difference = AVAudioTime.seconds(forHostTime: observed) - AVAudioTime.seconds(forHostTime: sourceHost)
                    NSLog("Groovelight: timed fade, incoming render missed its device clock by %.2f ms", 1000 * difference)
                } else {
                    NSLog("Groovelight: timed fade, %@", sourceHost == 0 ? "no prepared launch clock" : "no incoming render timestamp")
                }
                // A slow file decoder or an invalid device clock missed the planned entry.
                // Keep the normal transport alive with a short fade and accurate status.
                display.length = min(display.length, 4 * outgoingRate)
                display.outgoingStart = self.estimatedTime(at: .now)
                display.startedAt = .now
                incoming.setMatchRate(nil)
                display.tempoRatio = Double(incoming.effectiveRate) / outgoingRate
                matched = false
            }
            self.commitMix(next: next, outgoing: outgoing, incoming: incoming, decoder: decoder, display: display,
                           usePhase: usePhase, matched: matched, manual: manual, oneShot: oneShot)
        }
        if scheduled {
            pendingMixStart = boundary
            armedItem = next
            armedMix = Task {
                let expectedRate = decoder.processingFormat.sampleRate
                func graphReady() -> Bool {
                    abs(incoming.player.sourceNode.outputFormat(forBus: 0).sampleRate - expectedRate) < 1 &&
                        outgoing.player.sourceNode.outputPresentationLatency > 0 && incoming.player.sourceNode.outputPresentationLatency > 0
                }
                while !Task.isCancelled, mach_absolute_time() < host, !graphReady() {
                    try? await Task.sleep(for: .milliseconds(2))
                }
                guard !Task.isCancelled else { return }
                let now = mach_absolute_time()
                // Both clocks name source frames. Project the outgoing frame to the
                // shared output, then run back through the incoming processing chain.
                let physicalTime = AVAudioTime.seconds(forHostTime: host) + outgoing.latency
                let sourceTime = physicalTime - incoming.latency
                let launch = graphReady() && sourceTime > AVAudioTime.seconds(forHostTime: now) ? AVAudioTime.hostTime(forSeconds: sourceTime) : 0
                incoming.player.scheduledRenderHostTime = launch
                guard launch > 0 else { commit(0, .now); return }
                let delay = max(0, physicalTime - AVAudioTime.seconds(forHostTime: now))
                let audibleStart = Date.now.addingTimeInterval(delay)
                try? await Task.sleep(for: .seconds(delay))
                let timeout = ContinuousClock.now + .milliseconds(60)
                while !Task.isCancelled && incoming.player.firstRenderedHostTime == 0 && ContinuousClock.now < timeout {
                    try? await Task.sleep(for: .milliseconds(2))
                }
                guard !Task.isCancelled else { return }
                // A deck that never produced a frame must not take the queue: the outgoing song keeps playing.
                if incoming.player.firstRenderedHostTime == 0 {
                    handoffFailed(next, error: NSError(domain: "Groovelight", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "The incoming deck did not render any audio."]))
                } else {
                    commit(launch, audibleStart)
                }
            }
        } else if oneShot {
            // A one-shot handoff is not committed until the incoming deck really produces a frame.
            armedItem = next
            armedMix = Task {
                let deadline = ContinuousClock.now + .milliseconds(500)
                while !Task.isCancelled && incoming.player.firstRenderedHostTime == 0 && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(2))
                }
                guard !Task.isCancelled else { return }
                if incoming.player.firstRenderedHostTime == 0 {
                    handoffFailed(next, error: NSError(domain: "Groovelight", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "The incoming deck did not render any audio."]))
                } else {
                    commit(0, .now)
                }
            }
        } else {
            commit(0, .now)
        }
    }

    private func commitMix(next: PlayableItem, outgoing: Deck, incoming: Deck, decoder: any PCMDecoding,
                           display: MixDisplay, usePhase: Bool, matched: Bool, manual: Bool, oneShot: Bool) {
        mixDisplay = display
        let incomingStart = display.incomingStart
        matchedTempo = matched
        cancelTempoReturn()
        returnsToSongTempo = oneShot && matched
        failedHandoff = nil
        fadeLength = display.length / display.rate
        let swapBass = bassSwapEnabled && (!isAutomixing || matched)
        if let delay = display.echoDelay { outgoing.beginEcho(delay: delay) }
        if swapBass {
            let cutoffs = BassSwap.cutoffs(progress: 0)
            outgoing.setFadeFilters(lowPass: cutoffs.outgoingLowPass, highPass: nil)
            incoming.setFadeFilters(lowPass: nil, highPass: cutoffs.incomingHighPass)
        }
        // The incoming deck is now the current one.
        finishCurrentForReporting()
        queue.skipForward()
        queue.syncCurrent(to: next)
        activeIndex = incoming.index
        outgoing.tapGate.isOpen = false
        incoming.tapGate.isOpen = true
        currentDecoder = ObjectIdentifier(decoder)
        enqueuedNext = nil
        enqueuedDecoder = nil
        beginItem(next)
        if usePhase {
            currentTime = incomingStart
            lastTickTime = incomingStart
        }
        enqueueNextForGapless()

        isMixing = true
        mixProgress = 0
        // The crossfader runs from the outgoing deck's side to the incoming deck's side.
        let fromSide: Double = outgoing.index == 0 ? 0 : 1
        if manual {
            isManualMix = true
            crossfader = fromSide
            fade = (outgoing, Task {})
            applyVolumes()
            return
        }
        let realLength = fadeLength
        let task = Task { [weak self] in
            // Progress follows the clock, not the number of sleeps: a busy main actor makes each
            // 50 ms tick late, and the fade must still last the length that was asked for.
            let clock = ContinuousClock()
            let started = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(display.echoDelay == nil ? 50 : 20))
                guard let self, !Task.isCancelled else { break }
                let elapsed = clock.now - started
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                let progress = min(seconds / realLength, 1)
                self.mixProgress = progress
                self.crossfader = fromSide + (1 - 2 * fromSide) * progress
                if display.echoDelay != nil { outgoing.echoOut(progress: progress) }
                if swapBass {
                    let cutoffs = BassSwap.cutoffs(progress: BassSwapTiming.progress(at: progress, fadeLength: realLength))
                    outgoing.setFadeFilters(lowPass: cutoffs.outgoingLowPass, highPass: nil)
                    incoming.setFadeFilters(lowPass: nil, highPass: cutoffs.incomingHighPass)
                }
                self.applyVolumes()
                if progress >= 1 { break }
            }
            if !Task.isCancelled { self?.finishAutomaticFade() }
        }
        fade = (outgoing, task)
    }

    /// The automatic fade's task ends here. A mix the user has taken over with the crossfader is not ended.
    private func finishAutomaticFade() {
        guard !isManualMix else { return }
        completeFade(resumeGapless: true)
    }

    /// A transport change invalidates a future launch on the idle deck.
    private func cancelArmedMix() {
        let cancellingOneShotPending = pendingTransition?.oneShot == true || pendingRequestedMix != nil
        pendingMixStart = nil
        pendingTransition = nil
        pendingTarget = nil
        armedItem = nil
        if let armedMix {
            armedMix.cancel()
            self.armedMix = nil
            decks[1 - activeIndex].player.stop()
        }
        if cancellingOneShotPending {
            pendingRequestedMix = nil
            requestedMixWait?.cancel()
            requestedMixWait = nil
            suppressGaplessEnqueue = false
        }
    }

    private func completeFade(resumeGapless: Bool = false) {
        let wasSuppressed = suppressGaplessEnqueue
        cancelArmedMix()
        suppressGaplessEnqueue = false
        guard let fade else {
            if resumeGapless, wasSuppressed { enqueueNextForGapless() }
            return
        }
        self.fade = nil
        isMixing = false
        isManualMix = false
        mixProgress = 0
        mixDisplay = nil
        fadeLength = 0
        fade.task.cancel()
        fade.outgoing.player.stop()
        fade.outgoing.endEcho()
        fade.outgoing.levelTap.reset()
        fade.outgoing.setFadeFilters(lowPass: nil, highPass: nil)
        deck.setFadeFilters(lowPass: nil, highPass: nil)
        // The crossfader rests on the deck that plays now, and the other deck is silent.
        crossfader = activeIndex == 0 ? 0 : 1
        applyVolumes()
        deck.setRate(bitPerfect ? 1 : rate)
        let returnsAfterMix = !bitPerfect && (returnsToSongTempo || (matchedTempo && isAutomixing))
        if returnsAfterMix {
            returnToSongTempo()
        } else if !matchedTempo || bitPerfect {
            deck.setMatchRate(nil)
            returnsToSongTempo = false
        } else {
            // Legacy manual beatmatched mixes keep their matched rate, exactly as before one-shot Next existed.
            returnsToSongTempo = false
        }
        matchedTempo = false
        if resumeGapless, wasSuppressed { enqueueNextForGapless() }
    }

    private func cancelTempoReturn() {
        tempoReturn?.cancel()
        tempoReturn = nil
        returnsToSongTempo = false
    }

    /// Hold both decks at one tempo throughout the overlap. Once the outgoing
    /// deck is silent, ease the temporary multiplier back to one over eight bars.
    private func returnToSongTempo() {
        tempoReturn?.cancel()
        let initial = deck.matchRate
        guard abs(initial - 1) > 0.000001 else {
            deck.setMatchRate(nil)
            returnsToSongTempo = false
            return
        }
        let span = min(24, max(4, (queue.current?.measuredGrid?.secondsPerBar ?? 2) * 8))
        tempoReturn = Task { [weak self] in
            var elapsed = 0.0
            var previous = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                guard let self, self.isAutomixing || self.returnsToSongTempo, self.state != .stopped else {
                    self?.returnsToSongTempo = false
                    return
                }
                let now = ContinuousClock.now
                let delta = (now - previous).components
                previous = now
                // Do not move the clock beneath a pending, scheduled or paused transition.
                guard self.state == .playing, self.pendingMixStart == nil, !self.isMixing else { continue }
                elapsed += (Double(delta.seconds) + Double(delta.attoseconds) / 1e18) * Double(self.rate)
                if elapsed >= span {
                    self.deck.setMatchRate(nil)
                    self.tempoReturn = nil
                    self.returnsToSongTempo = false
                    return
                }
                let t = elapsed / span
                self.deck.setMatchRate(initial + (1 - initial) * Float(t * t * (3 - 2 * t)))
            }
        }
    }

    // MARK: - Bit-perfect output

    private func applyBitPerfect(wasOn: Bool) {
        let waitingToStart = rateChange != nil
        cancelRateChange()
        if bitPerfect {
            // Bit-perfect output bypasses tempo matching, so an easing return to the song's own tempo must not
            // keep pitching a deck underneath it.
            cancelTempoReturn()
            for deck in decks { deck.setMatchRate(nil) }
        }
        applyEqualizer()
        for deck in decks {
            deck.setRate(bitPerfect ? 1 : rate)
            deck.setGain(bitPerfect ? nil : gain(for: queue.current))
        }
        // Restore through the original device before the deck mixers apply the app's chosen level again.
        if wasOn, let original = originalDeviceVolume {
            original.device.setVolume(original.volume)
        }
        originalDeviceVolume = nil
        completeFade()
        if bitPerfect {
            bitPerfectRateDevice = device
            originalDeviceRate = device?.sampleRate
            // Follow the device's volume only when it actually exposes a volume control.
            if let device, let deviceVolume = device.volume {
                originalDeviceVolume = (device, deviceVolume)
                isSyncingDeviceVolume = true
                volume = deviceVolume
                isSyncingDeviceVolume = false
            }
        } else {
            if let original = originalDeviceRate, let device {
                #if os(macOS)
                scheduleDeviceChange {
                    guard device.requestSampleRate(original) else { return false }
                    return await device.settled(at: original)
                }
                #else
                device.switchTo(sampleRate: original)
                #endif
            }
            originalDeviceRate = nil
            bitPerfectRateDevice = nil
        }
        applyVolumes()
        updateExclusiveAccess()
        refreshEnqueuedNext(force: true)
        // A song playing now moves to its own rate (or back) right away.
        if waitingToStart {
            startCurrent()
        } else if state == .playing, bitPerfect, let decoderRate = currentFileRate, abs(decoderRate - (device?.sampleRate ?? 0)) >= 1 {
            restartCurrent()
        }
        updateOutputStatus()
    }

    /// The current song's sample rate, from the item or the device-independent decoder format.
    private var currentFileRate: Double? {
        guard let item = queue.current else { return nil }
        if let rate = item.sampleRate, rate > 0 { return rate }
        return (try? Self.makeDecoder(for: item)).flatMap { decoder in
            (try? decoder.open()).map { decoder.processingFormat.sampleRate }
        }
    }

    /// Returns true if the start is deferred or failed. A later transport command cancels the old start.
    private func prepareDevice(for decoder: any PCMDecoding, item: PlayableItem) -> Bool {
        guard let device else { return false }
        let rate = decoder.processingFormat.sampleRate
        guard rate > 0, abs(device.sampleRate - rate) >= 1 || device.bitDepth.map({ $0 < 24 }) == true else { return false }
        let target = device.supports(sampleRate: rate) ? rate : Self.closestRate(to: rate, in: device.availableSampleRates)
        guard let target else { return false }
        // Switching under a running engine would glitch: stop first (the song starts right after).
        suspendForDevice(item)
        #if os(macOS)
        guard device.requestSampleRate(target) else {
            outputFailed(item, reason: "The device declined the requested sample rate.")
            return true
        }
        if abs(device.sampleRate - target) < 1 { return false }
        let settling = scheduleDeviceChange { await device.settled(at: target) }
        rateChange = Task { [weak self] in
            let ready = await settling.value
            guard let self, !Task.isCancelled else { return }
            self.rateChange = nil
            guard let current = self.queue.current, current.id == item.id, current.url == item.url else { return }
            guard ready, device == self.device else {
                self.outputFailed(current, reason: "The device did not settle at the requested sample rate.")
                return
            }
            self.startPrepared(decoder, item: current)
        }
        return true
        #else
        device.switchTo(sampleRate: target)
        return false
        #endif
    }

    /// The lowest supported rate above `rate` (no information lost), else the highest one.
    static func closestRate(to rate: Double, in ranges: [ClosedRange<Double>]) -> Double? {
        let rates = ranges.map(\.lowerBound).sorted()
        return rates.first { $0 >= rate } ?? rates.last
    }

    /// Plays the current song again from where it was (after the device changed rate).
    private func restartCurrent() {
        pendingStartTime = currentTime
        startCurrent()
    }

    private func updateExclusiveAccess() {
        device?.setExclusive(bitPerfect && exclusiveAccess)
    }

    /// Gives the device back (exclusive access) and restores its original rate and volume when the app quits.
    public func releaseOutputDevice() {
        cancelRateChange()
        device?.setExclusive(false)
        if let original = originalDeviceVolume {
            original.device.setVolume(original.volume)
            originalDeviceVolume = nil
        }
        if bitPerfect, let original = originalDeviceRate { device?.switchTo(sampleRate: original) }
    }

    private func updateOutputStatus() {
        guard let device else {
            output = OutputStatus()
            return
        }
        var status = OutputStatus(deviceName: device.name, deviceRate: device.sampleRate, deviceBitDepth: device.bitDepth,
                                  fileRate: currentFileRate, fileBitDepth: queue.current?.bitDepth)
        if bitPerfect, queue.current != nil {
            if let file = status.fileRate, abs(file - status.deviceRate) >= 1 {
                status.notes.append(String(format: "%@ does not support %g kHz: resampled to %g kHz.",
                                           status.deviceName ?? "The device", file / 1_000, status.deviceRate / 1_000))
            }
            if let fileBits = status.fileBitDepth, let deviceBits = status.deviceBitDepth, deviceBits < fileBits {
                status.notes.append("The device takes \(deviceBits)-bit samples: the file's \(fileBits)-bit samples are reduced.")
            }
            if exclusiveAccess, device.hogOwner != ProcessInfo.processInfo.processIdentifier {
                status.notes.append("Another app holds the device: other sounds can mix in.")
            }
            status.isBitPerfect = status.notes.isEmpty
        }
        output = status
    }

    // MARK: - Loudness

    /// The gain normalization applies to `item` (dB), nil when off or unknown.
    private func gain(for item: PlayableItem?) -> Double? {
        guard let item, !bitPerfect else { return nil }
        switch normalization {
        case .off: return nil
        case .track: return item.trackGain
        case .album: return item.albumGain ?? item.trackGain
        }
    }

    // MARK: - Engine callbacks (hopped to the main actor)

    fileprivate func engineNowPlayingChanged(deck source: Deck, decoder: ObjectIdentifier?) {
        guard source === deck, state != .stopped, let decoder, decoder != currentDecoder else { return }
        currentDecoder = decoder
        guard decoder == enqueuedDecoder, let current = queue.current else { return }
        // Gapless transition to the item we pre-enqueued (repeat one enqueues the same item again).
        finishCurrentForReporting()
        if queue.repeatMode == .one, enqueuedNext == current {
            beginItem(current)
        } else if let enqueued = enqueuedNext {
            queue.advanceAfterEnd()
            queue.syncCurrent(to: enqueued)
            deck.setGain(gain(for: enqueued))
            beginItem(enqueued)
        }
        updateOutputStatus()
        enqueuedNext = nil
        enqueuedDecoder = nil
        enqueueNextForGapless()
    }

    fileprivate func engineEndOfAudio(deck source: Deck) {
        // The deck that faded out reached its end: nothing to do, the other one plays on.
        guard source === deck, state != .stopped else { return }
        finishCurrentForReporting()
        if stopsAfterCurrentItem {
            // Sleep timer: the next song is ready, but playback stops here.
            stopsAfterCurrentItem = false
            queue.advanceAfterEnd()
            state = .stopped
            currentTime = 0
            duration = queue.current?.duration ?? 0
            ticker?.cancel()
            analyzer.reset()
            onStoppedAfterItem?()
            return
        }
        if queue.advanceAfterEnd() != nil {
            startCurrent()
        } else {
            state = .stopped
            currentTime = 0
            ticker?.cancel()
            analyzer.reset()
        }
    }

    func engineStateChanged(deck source: Deck, _ newState: AudioPlayer.PlaybackState) {
        guard source === deck, state != .stopped, source.player.playbackState == newState else { return }
        switch newState {
        case .playing: state = .playing
        case .paused: state = .paused
        case .stopped: if queue.current == nil { state = .stopped }
        @unknown default: break
        }
    }

    func engineError(deck source: Deck, _ error: Error) {
        // A failure on the idle deck aborts the handoff that was waiting for it, in place.
        if source !== deck, !isMixing, let next = armedItem ?? pendingTarget ?? pendingRequestedMix {
            handoffFailed(next, error: error)
            return
        }
        guard source === deck, state != .stopped else { return }
        if source.player.playbackState == .stopped, let current = queue.current {
            pendingStartTime = currentTime
            outputFailed(current, reason: error.localizedDescription)
        } else {
            lastError = error.localizedDescription
        }
    }
}

/// One player and its processing chain: `source -> time pitch -> loudness gain -> EQ -> mixer (FFT tap)`.
final class Deck: @unchecked Sendable {
    let index: Int
    let player = AudioPlayer()
    let equalizer = EqualizerNode()
    let timePitch = AVAudioUnitTimePitch()
    /// The DJ pitch fader: speed and pitch move together, the way a turntable's does. Used to match the next
    /// song's tempo to the one playing, where a DJ would not use key lock.
    let varispeed = AVAudioUnitVarispeed()
    /// Volume normalization: an EQ without bands, used for its global gain.
    let gainNode = AVAudioUnitEQ(numberOfBands: 0)
    /// Two filters for the beat-matched bass swap: band 0 low-passes the outgoing deck, band 1
    /// high-passes the incoming one until the bass changes hands.
    let fadeEQ = AVAudioUnitEQ(numberOfBands: 2)
    private let echo = AVAudioUnitDelay()
    private var preEchoGain: Float?
    let tapGate = TapGate()
    /// Recent loudness of this deck, for the two mini waveforms in the player bar.
    let levelTap = LevelTap()
    var bridge: DelegateBridge?

    init(index: Int, analyzer: SpectrumAnalyzer) {
        self.index = index
        timePitch.bypass = true
        varispeed.bypass = true
        gainNode.bypass = true
        echo.bypass = true
        fadeEQ.bands[0].filterType = .lowPass
        fadeEQ.bands[1].filterType = .highPass
        fadeEQ.bands[0].bypass = true
        fadeEQ.bands[1].bypass = true
        Self.installProcessing(on: player, chain: chain, analyzer: analyzer,
                               gate: tapGate, level: levelTap)
    }

    /// The user's playback speed setting (the controller's `rate`).
    private(set) var baseRate: Float = 1
    /// The tempo-match ratio (the pitch fader), nil when off.
    private(set) var matchRateValue: Float?
    /// Key lock: apply the tempo match to the time pitch node (pitch preserved) instead of varispeed.
    var keyLock = false {
        didSet { applyRate() }
    }

    func setRate(_ rate: Float) {
        baseRate = rate
        applyRate()
    }

    /// The DJ pitch fader: plays the song at another speed (nil: off).
    func setMatchRate(_ rate: Float?) {
        matchRateValue = rate
        applyRate()
    }

    /// The sampler sets the clock for both decks. Key lock cancels its pitch change
    /// in cents, leaving output beat spacing under the same sample-rate conversion.
    private func applyRate() {
        let match = matchRateValue ?? 1
        let playbackRate = baseRate * match
        varispeed.rate = playbackRate
        varispeed.bypass = abs(playbackRate - 1) < 0.000001
        let pitchRatioToCancel = baseRate * (keyLock ? match : 1)
        timePitch.rate = 1
        timePitch.pitch = -1200 * log2(pitchRatioToCancel)
        timePitch.bypass = abs(timePitch.pitch) < 0.001
        player.sourceRenderRate = Double(effectiveRate)
    }

    var effectiveRate: Float { varispeed.bypass ? 1 : varispeed.rate }
    var matchRate: Float { matchRateValue ?? 1 }

    /// Filters used during a beat-matched fade; nil disables that band.
    func setFadeFilters(lowPass: Double?, highPass: Double?) {
        func set(_ band: AVAudioUnitEQFilterParameters, to hz: Double?) {
            if let hz {
                band.frequency = Float(min(max(hz, 20), 20_000))
                band.bypass = false
            } else {
                band.bypass = true
            }
        }
        set(fadeEQ.bands[0], to: lowPass)
        set(fadeEQ.bands[1], to: highPass)
    }

    /// Feed the delay a short slice of the outgoing song, then close its
    /// input. The repeats decay under the incoming song at its native speed.
    func beginEcho(delay: Double) {
        echo.reset()
        echo.delayTime = delay
        echo.feedback = 34
        echo.lowPassCutoff = 6000
        echo.wetDryMix = 0
        preEchoGain = gainNode.bypass ? nil : gainNode.globalGain
        gainNode.globalGain = preEchoGain ?? 0
        gainNode.bypass = false
        echo.bypass = false
    }

    func echoOut(progress: Double) {
        echo.wetDryMix = Float(100 * min(1, progress / 0.35))
        let close = Float(min(1, max(0, (progress - 0.2) / 0.25)))
        gainNode.globalGain = (preEchoGain ?? 0) * (1 - close) - 96 * close
    }

    func endEcho() {
        guard !echo.bypass else { return }
        echo.bypass = true
        echo.reset()
        setGain(preEchoGain.map(Double.init))
        preEchoGain = nil
    }

    /// Loudness gain in dB (nil: none). Boosts are limited, as the songs' peaks are not known.
    func setGain(_ gain: Double?) {
        guard let gain else {
            gainNode.bypass = true
            return
        }
        gainNode.globalGain = Float(min(max(gain, -24), 6))
        gainNode.bypass = false
    }

    /// Connects the chain between the source and the mixer and taps the mixer for the analyzer.
    /// Nonisolated on purpose: these closures run on SFBAudioEngine / AVAudioEngine threads, and closures formed in a
    /// main-actor context would trap there under Swift 6 isolation checks.
    nonisolated private static func installProcessing(on player: AudioPlayer, chain: [AVAudioNode], analyzer: SpectrumAnalyzer,
                                                      gate: TapGate, level: LevelTap) {
        let sourceNode = player.sourceNode
        player.modifyProcessingGraph { engine in
            let format = sourceNode.outputFormat(forBus: 0)
            for node in chain { engine.attach(node) }
            engine.disconnectNodeOutput(sourceNode)
            engine.connect(sourceNode, to: chain[0], format: format)
            Self.connect(chain, to: engine.mainMixerNode, in: engine, format: format)
            engine.mainMixerNode.installTap(onBus: 0, bufferSize: AVAudioFrameCount(SpectrumAnalyzer.fftSize), format: nil) { buffer, _ in
                // Every deck reports its level (the two waveforms show a mix blending); only the deck
                // playing the current song feeds the visualizer.
                if let channels = buffer.floatChannelData {
                    let frames = Int(buffer.frameLength)
                    let channelCount = Int(buffer.format.channelCount)
                    var sum: Float = 0
                    var count = 0
                    // Every fourth sample is plenty for a level and keeps the audio thread cheap.
                    for frame in stride(from: 0, to: frames, by: 4) {
                        for channel in 0..<channelCount {
                            let sample = channels[channel][frame]
                            sum += sample * sample
                        }
                        count += channelCount
                    }
                    if count > 0, buffer.format.sampleRate > 0 {
                        level.push((sum / Float(count)).squareRoot(), seconds: Float(frames) / Float(buffer.format.sampleRate))
                    }
                }
                if gate.isOpen { analyzer.process(buffer) }
            }
        }
    }

    nonisolated static func connect(_ chain: [AVAudioNode], to mixer: AVAudioNode, in engine: AVAudioEngine, format: AVAudioFormat) {
        for (node, nextNode) in zip(chain, chain.dropFirst() + [mixer]) {
            engine.connect(node, to: nextNode, format: format)
        }
    }

    var chain: [AVAudioNode] { [timePitch, varispeed, gainNode, fadeEQ, echo, equalizer.node] }

    /// Presentation time from the source. The time-pitch stage sits before
    /// varispeed, so its buffered source frames run at the deck's effective rate.
    var latency: TimeInterval {
        let reported = player.sourceNode.outputPresentationLatency
        let upstreamAdjustment = timePitch.latency * (1 / Double(effectiveRate) - 1)
        return max(0, reported + upstreamAdjustment)
    }
}

/// A flag read on the audio thread: whether a deck's tap feeds the analyzer.
/// A short history of a deck's loudness, written on the audio thread and read by the UI.
final class LevelTap: @unchecked Sendable {
    /// One tap buffer: its loudness (RMS) and how long it lasted.
    struct Sample: Sendable {
        var level: Float
        var seconds: Float
    }

    /// A fixed ring written from the audio thread: no allocation or moving of elements there,
    /// and os_unfair_lock hands the writer's priority to whoever holds it (the UI reader).
    private var lock = os_unfair_lock_s()
    private static let capacity = 64
    private var ring = [Sample](repeating: Sample(level: 0, seconds: 0), count: LevelTap.capacity)
    /// How many samples were ever written (the ring keeps the last 64 of them).
    private var written = 0

    func push(_ level: Float, seconds: Float) {
        os_unfair_lock_lock(&lock)
        ring[written % Self.capacity] = Sample(level: level, seconds: max(seconds, 0))
        written &+= 1
        os_unfair_lock_unlock(&lock)
    }

    /// Oldest first, at most 64 samples.
    func snapshot() -> [Sample] {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let count = min(written, Self.capacity)
        return (0..<count).map { ring[(written - count + $0) % Self.capacity] }
    }

    /// Forgets the history (a deck that stopped should not keep showing its last bars).
    func reset() {
        os_unfair_lock_lock(&lock)
        written = 0
        os_unfair_lock_unlock(&lock)
    }
}

final class TapGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false

    var isOpen: Bool {
        get { lock.withLock { open } }
        set { lock.withLock { open = newValue } }
    }
}

/// Receives SFBAudioEngine delegate callbacks on its internal threads and forwards them to the main actor.
final class DelegateBridge: NSObject, AudioPlayer.Delegate, @unchecked Sendable {
    weak var owner: PlaybackController?
    let deck: Deck

    @MainActor init(owner: PlaybackController, deck: Deck) {
        self.owner = owner
        self.deck = deck
    }

    func audioPlayer(_ audioPlayer: AudioPlayer, reconfigureProcessingGraph engine: AVAudioEngine, with format: AVAudioFormat) -> AVAudioNode {
        let chain = deck.chain
        Deck.connect(chain, to: engine.mainMixerNode, in: engine, format: format)
        return chain[0]
    }

    func audioPlayer(_ audioPlayer: AudioPlayer, nowPlayingChanged nowPlaying: (any PCMDecoding)?) {
        let decoder = nowPlaying.map { ObjectIdentifier($0) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.owner?.engineNowPlayingChanged(deck: self.deck, decoder: decoder)
        }
    }

    func audioPlayerEndOfAudio(_ audioPlayer: AudioPlayer) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.owner?.engineEndOfAudio(deck: self.deck)
        }
    }

    func audioPlayer(_ audioPlayer: AudioPlayer, playbackStateChanged playbackState: AudioPlayer.PlaybackState) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.owner?.engineStateChanged(deck: self.deck, playbackState)
        }
    }

    func audioPlayer(_ audioPlayer: AudioPlayer, encounteredError error: Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.owner?.engineError(deck: self.deck, error)
        }
    }
}
