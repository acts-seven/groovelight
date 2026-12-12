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
    /// The player's speed setting: the fade runs length / rate of real time.
    public var rate: Double

    public func progress(elapsed: TimeInterval) -> Double {
        length > 0 ? min(max(elapsed * rate / length, 0), 1) : 1
    }

    public var progress: Double { progress(elapsed: Date.now.timeIntervalSince(startedAt)) }
}

/// Where the sound goes and whether it gets there untouched (bit-perfect).
public struct OutputStatus: Equatable, Sendable {
    public var deviceName: String?
    public var deviceRate: Double = 0
    public var deviceBitDepth: Int?
    public var fileRate: Double?
    public var fileBitDepth: Int?
    /// Bit-perfect mode is on and nothing changes the samples on the way: same rate, deep enough format, no processing.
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
            if bitPerfect {
                // The samples stay untouched: the device's own volume changes instead (when it has one).
                if !isSyncingDeviceVolume { device?.setVolume(volume) }
            } else {
                applyVolumes()
            }
            onVolumeChanged?(volume)
        }
    }

    /// Bit-perfect playback: the output device follows each song's sample rate and nothing in the app changes the
    /// samples (EQ, speed, normalization and crossfade are bypassed; the volume slider moves the device's volume).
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

    /// Auto Mix: Next mixes into the following song instead of cutting to it, even across an album boundary.
    public var isAutomixing = false
    /// Bars in one mix phrase (8, 16 or 32): a beat-matched mix overlaps exactly this many bars, so the
    /// incoming song's first beat lands on the first bar of the outgoing song's last phrase.
    public var mixPhraseBars: Int = 16
    /// Start a song (and bring one into a mix) on its first kick, rather than in whatever intro comes before it.
    public var cueAtFirstKick = true
    /// Where in the current song a requested mix will start (the next phrase boundary), while it waits.
    public private(set) var pendingMixStart: TimeInterval?
    /// How long a manual mix waits for the phrase boundary before settling for the next bar.
    private static let maxMixWait: TimeInterval = 8

    /// Playback speed (0.5 to 2), keeping the pitch.
    public var rate: Float = 1 {
        didSet {
            // Out of range: clamp (this setter runs again once with the clamped value). With @Observable, assigning
            // unconditionally here would recurse forever.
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

    /// Called when the volume changes (to remember it across launches).
    @ObservationIgnored public var onVolumeChanged: ((Float) -> Void)?
    /// Where a restored song starts when Play is pressed.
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
            queue.repeatMode = newValue
            refreshEnqueuedNext()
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

    /// Called when an item starts playing (manual start or gapless transition).
    @ObservationIgnored public var onItemStarted: ((PlayableItem) -> Void)?
    /// Called when an item stops being current, with the seconds actually listened to.
    @ObservationIgnored public var onItemFinished: ((PlayableItem, TimeInterval) -> Void)?
    /// A song could not be opened (and was skipped).
    @ObservationIgnored public var onItemFailed: ((PlayableItem) -> Void)?

    public let analyzer = SpectrumAnalyzer()

    /// The two players; `deck` is the one playing the current song.
    @ObservationIgnored private let decks: [Deck]
    @ObservationIgnored private var activeIndex = 0
    var deck: Deck { decks[activeIndex] }
    /// Which deck is playing the current song (the other one is fading out or idle).
    public var activeDeckIndex: Int { activeIndex }
    /// The current deck's playback rate (1 at normal speed), to map the waveform to song time.
    public var currentDeckRate: Double { Double(deck.effectiveRate) }
    /// Set the Auto Mix master tempo from the current song (called when Auto Mix turns on).
    public func setMasterTempo(_ bpm: Double) {
        masterTempo = bpm
    }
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
    /// Eases the pitch fader of the song that came in back to its own tempo.
    @ObservationIgnored private var matchGlide: Task<Void, Never>?
    /// The tempo the Auto Mix set holds. Songs are matched to it instead of drifting from song to song.
    /// Set when Auto Mix turns on; updated when a song plays at its own speed (unmatched or unable to match).
    @ObservationIgnored private var masterTempo: Double?
    /// How long the pitch fader takes to come back after a mix.
    private static let matchGlideSeconds: Double = 12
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
    /// Decoders of the current and enqueued items. The engine reports transitions by decoder: tracks of one CUE sheet
    /// share a file, so URLs cannot tell them apart.
    @ObservationIgnored private var currentDecoder: ObjectIdentifier?
    @ObservationIgnored private var enqueuedDecoder: ObjectIdentifier?
    @ObservationIgnored private var listenedSeconds: TimeInterval = 0
    @ObservationIgnored private var lastTickTime: TimeInterval = 0

    public init() {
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

    /// `position`: seconds into the first song (a queue taken over from another device), applied once it plays.
    public func play(_ items: [PlayableItem], startAt index: Int = 0, shuffle: Bool = false, position: TimeInterval = 0) {
        completeFade()
        finishCurrentForReporting()
        queue.set(items, startAt: index, shuffle: shuffle)
        if position > 0 { pendingStartTime = position }
        startCurrent()
    }

    /// Puts back a saved queue without playing: the current song shows at `position` and starts there on Play.
    public func restore(_ snapshot: PlayQueue.Snapshot, items: [Int64: PlayableItem], position: TimeInterval) {
        guard state == .stopped, queue.current == nil else { return }
        queue.restore(snapshot, items: items)
        guard let item = queue.current else { return }
        duration = item.duration
        let start = position > 0 && position < item.duration - 1 ? position : 0
        pendingStartTime = start
        currentTime = start
    }

    public func togglePlayPause() {
        switch state {
        case .playing: pause()
        case .paused: resume()
        case .stopped: startCurrent()
        }
    }

    public func pause() {
        completeFade()
        if player.pause() { state = .paused }
    }

    public func resume() {
        if player.resume() { state = .playing }
    }

    public func stop() {
        completeFade()
        finishCurrentForReporting()
        player.stop()
        state = .stopped
        currentTime = 0
        analyzer.reset()
        for deck in decks { deck.levelTap.reset() }
        ReadAhead.shared.keep([])
    }

    public func next() {
        completeFade()
        // Auto Mix: blend into the next song rather than cutting to it (when there is one and it can start).
        if isAutomixing, queue.nextForAutoAdvance != nil {
            mixNextNow()
            // A mix that is waiting for the phrase boundary counts as started: the ticker finishes the job.
            if fade != nil || pendingMixStart != nil { return }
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
        completeFade()
        finishCurrentForReporting()
        if queue.jump(to: index) != nil { startCurrent() }
    }

    public func seek(to time: TimeInterval) {
        // A restored song not started yet: it will start there.
        if state == .stopped, queue.current != nil {
            pendingStartTime = time
            currentTime = time
            return
        }
        completeFade()
        if player.seek(time: time) {
            currentTime = time
            lastTickTime = time
            deck.levelTap.reset()
        }
    }

    public func playNext(_ items: [PlayableItem]) {
        let wasEmpty = queue.current == nil
        queue.playNext(items)
        if wasEmpty { startCurrent() } else { refreshEnqueuedNext() }
    }

    public func playLater(_ items: [PlayableItem]) {
        let wasEmpty = queue.current == nil
        queue.playLater(items)
        if wasEmpty { startCurrent() } else { refreshEnqueuedNext() }
    }

    /// Removes everything waiting in Up Next; the song playing stays.
    public func clearUpNext() {
        queue.removeUpcoming()
        refreshEnqueuedNext(force: true)
    }

    public func removeFromQueue(at index: Int) {
        queue.remove(at: index)
        refreshEnqueuedNext()
    }

    public func moveInQueue(fromOffsets source: IndexSet, toOffset destination: Int) {
        queue.move(fromOffsets: source, toOffset: destination)
        refreshEnqueuedNext()
    }

    public func setShuffle(_ enabled: Bool) {
        queue.setShuffle(enabled)
        refreshEnqueuedNext()
    }

    // MARK: - Internals

    private func startCurrent() {
        guard let item = queue.current else {
            stop()
            return
        }
        do {
            let decoder = try Self.makeDecoder(for: item)
            if bitPerfect { prepareDevice(for: decoder) }
            deck.setGain(gain(for: item))
            // A song that starts fresh plays at its own tempo: the pitch fader goes back to the middle.
            matchGlide?.cancel()
            deck.setMatchRate(nil)
            // A song starts on its first kick, not in an intro that has none. A position asked for wins.
            if cueAtFirstKick, pendingStartTime == nil, let firstKick = item.firstKick, firstKick > 0 {
                pendingStartTime = max(0, firstKick - 0.02)
            }
            // A song taken over from another device starts where it was: the decoder is moved there before it plays,
            // rather than playing from the start and jumping (a click, then a retry every tick until the engine seeks).
            let startedAt = Self.seekBeforePlaying(decoder, to: pendingStartTime)
            try player.play(decoder)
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
            lastError = "\(item.title): \(error.localizedDescription)"
            onItemFailed?(item)
            // Skip unplayable files instead of stopping the whole queue.
            if queue.skipForward() != nil, queue.current != item { startCurrent() } else { stop() }
        }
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

    private func enqueueNextForGapless() {
        // Only the songs playing and next stay read into memory (see ReadAhead).
        let readAhead = ReadAhead.shared
        readAhead.keep(Set([queue.current?.url, queue.nextForAutoAdvance?.url].compactMap { $0 }))
        guard !stopsAfterCurrentItem, let next = queue.nextForAutoAdvance else { return }
        // The next song is read into memory first, then handed to the engine (or to the crossfade), so it plays
        // without touching the disk. Songs are far longer than reading one takes.
        guard readAhead.isReady(next.url) else {
            readAhead.load(next.url) { [weak self] in
                guard let self, self.state != .stopped, self.enqueuedNext == nil, self.queue.nextForAutoAdvance == next else { return }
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
        guard let time, time > 0 else { return nil }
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
        return min(currentTime + elapsed * Double(rate), max(duration, currentTime))
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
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
            let time = max(rendered - deck.latency * Double(deck.timePitch.bypass ? 1 : deck.timePitch.rate), 0)
            let delta = time - lastTickTime
            // Only count forward progress at roughly real-time speed (ignores seeks).
            if delta > 0, delta < 1 { listenedSeconds += delta }
            lastTickTime = time
            currentTime = time
        }
        if let total = player.totalTime, total > 0 { duration = total }
        // A mix asked for mid-phrase starts on the boundary it was waiting for.
        if let pending = pendingMixStart, currentTime >= pending - 0.13 {
            pendingMixStart = nil
            requestMix(waitForBoundary: false)
        }
        startCrossfadeIfDue()
        applyVolumes()
    }

    /// Puts the volume on both decks through the crossfader: the fader's side at full level, the other
    /// deck silent, and both on equal-power curves while a mix runs. Every volume change comes through
    /// here, and the ticker re-checks it, so no path can leave the output at a stale level.
    private func applyVolumes() {
        guard !bitPerfect else { return }
        let gains = crossfadeCurve.gains(at: crossfader)
        decks[0].player.mainMixerNode.outputVolume = volume * gains.outgoing
        decks[1].player.mainMixerNode.outputVolume = volume * gains.incoming
    }

    /// The output level of each deck, for tests and diagnostics.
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
    var deckRates: [Float] { decks.map { $0.timePitch.rate } }
    /// Where each deck's pitch fader stands (1: off), for tests and diagnostics.
    var deckMatchRates: [Float] { decks.map { $0.matchRate } }
    /// Which deck is playing, for tests.
    var currentDeckIndex: Int { activeIndex }

    /// The tempo the Auto Mix set is really going at: the master tempo, or the current song's effective
    /// tempo when Auto Mix is off. Matches are made against this so the set holds one speed.
    private var effectiveTempo: Double {
        masterTempo ?? (queue.current?.bpm ?? 0) * Double(deck.effectiveRate)
    }

    /// The speed the next song must play at to sit on the current tempo, or nil when it cannot be matched within
    /// the stretch limit (then it plays at its own speed and the set takes its tempo from it).
    private func matchRate(for next: PlayableItem) -> Double? {
        guard beatmatchEnabled, let incoming = next.bpm, incoming > 0 else { return nil }
        let outgoing = effectiveTempo
        guard outgoing > 0 else { return nil }
        let raw = outgoing / MixPlanner.octaveAdjusted(incoming, nearest: outgoing)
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
        if abs(clamped - (activeIndex == 0 ? 0 : 1)) < 0.001 { completeFade() }
    }

    /// Starts the next song on the other deck, beat-matched, and leaves the blend to the crossfader.
    private func startManualMix() {
        guard fade == nil, state == .playing, !bitPerfect,
              let next = queue.nextForAutoAdvance, canMix(to: next),
              let decoder = try? Self.makeDecoder(for: next) else { return }
        var incomingStart: TimeInterval = 0
        let ratio: Double? = matchRate(for: next)
        if beatmatchEnabled, let current = queue.current,
           let outgoingGrid = Self.grid(for: current), let incomingGrid = Self.grid(for: next) {
            let plan = MixPlanner.plan(outgoing: outgoingGrid, incoming: incomingGrid, at: currentTime, crossfade: 30,
                                       pitchMode: pitchMode)
            incomingStart = plan.incomingStart
        }
        if cueAtFirstKick, let firstKick = next.firstKick, firstKick > incomingStart { incomingStart = firstKick }
        let startedAt = Self.seekBeforePlaying(decoder, to: ratio == nil ? nil : incomingStart)
        beginCrossfade(next: next, outgoing: deck, incoming: decks[1 - activeIndex], decoder: decoder,
                       length: 30, incomingStart: startedAt ?? 0,
                       usePhase: startedAt != nil, tempoRatio: ratio, manual: true)
    }

    // MARK: - Crossfade

    /// Whether the move to `next` fades (rather than following gaplessly).
    private func shouldCrossfade(to next: PlayableItem) -> Bool {
        crossfadeDuration > 0 && canMix(to: next)
    }

    /// Whether two songs can be mixed at all (the explicit Mix command does not need crossfade enabled).
    private func canMix(to next: PlayableItem) -> Bool {
        guard !bitPerfect, let current = queue.current, next != current else { return false }
        // Auto Mix blends across album boundaries too: the same-album rule is for the automatic end-of-song fade.
        if crossfadeSkipsSameAlbum, !isAutomixing, let album = current.albumKey, album == next.albumKey { return false }
        return true
    }

    /// A measured beat grid for an item. A BPM tag has no phase, so it cannot align two songs by itself.
    private static func grid(for item: PlayableItem) -> BeatGrid? {
        guard let bpm = item.bpm, bpm > 0, let phase = item.beatPhase else { return nil }
        return BeatGrid(bpm: bpm, firstBeat: phase,
                        beatsPerBar: item.beatsPerBar ?? 4, barsPerPhrase: item.barsPerPhrase ?? 8)
    }

    /// Tempo ratio from BPM tags when there is no measured beat grid.
    private func bpmRatio(for next: PlayableItem) -> Double? {
        guard beatmatchEnabled, let outgoing = queue.current?.bpm, let incoming = next.bpm,
              outgoing > 0, incoming > 0 else { return nil }
        return MixPlanner.tempoRatio(outgoing: outgoing, incoming: incoming)
    }

    /// Starts a beat-matched mix into the next song now, over the crossfade/mix length, rather than
    /// waiting for the end of the current song. Used by Auto Mix and the Mix to Next Now command.
    /// With a measured grid the mix waits for the next phrase boundary (or the next bar when the phrase is
    /// too far away) instead of cutting in mid-phrase; <<BT>>pendingMixStart<<BT>> holds that time until the ticker reaches it.
    public func mixNextNow() {
        requestMix(waitForBoundary: true)
    }

    private func requestMix(waitForBoundary: Bool) {
        guard fade == nil, !stopsAfterCurrentItem, state == .playing,
              let next = queue.nextForAutoAdvance, canMix(to: next),
              duration - currentTime > 1 else { return }
        var outgoingGrid: BeatGrid?
        var incomingGrid: BeatGrid?
        if beatmatchEnabled, let current = queue.current {
            outgoingGrid = Self.grid(for: current)
            incomingGrid = Self.grid(for: next)
        }
        if waitForBoundary, let outgoingGrid, incomingGrid != nil,
           let boundary = MixPlanner.nextPhraseStart(outgoing: outgoingGrid, at: currentTime, maxWait: Self.maxMixWait),
           boundary.start > currentTime + 0.13 {
            pendingMixStart = boundary.start
            return
        }
        pendingMixStart = nil
        // The explicit mix command always has a length, even when crossfade is off in Settings.
        let configured = crossfadeDuration > 0 ? crossfadeDuration : 30
        let length = min(configured, duration - currentTime - 0.05)
        guard length >= 0.5 else { return }
        let outgoing = deck
        let incoming = decks[1 - activeIndex]
        guard let decoder = try? Self.makeDecoder(for: next) else { return }

        var incomingStart: TimeInterval = 0
        let ratio: Double? = matchRate(for: next)
        if let outgoingGrid, let incomingGrid {
            let plan = MixPlanner.plan(outgoing: outgoingGrid, incoming: incomingGrid,
                                       at: currentTime, crossfade: length, pitchMode: pitchMode)
            incomingStart = plan.incomingStart
        }
        // The incoming song enters on its first kick, not in an intro that has none.
        if cueAtFirstKick, let firstKick = next.firstKick, firstKick > incomingStart { incomingStart = firstKick }
        NSLog("Groovelight: mix into %@ - beatmatch %@, rate %.4f, from %.1f BPM to %.1f BPM, starts at %.2f s",
              next.title, beatmatchEnabled ? "on" : "off", ratio ?? 1,
              queue.current?.bpm ?? 0, next.bpm ?? 0, incomingStart)
        let startedAt = Self.seekBeforePlaying(decoder, to: ratio == nil ? nil : incomingStart)
        beginCrossfade(next: next, outgoing: outgoing, incoming: incoming, decoder: decoder,
                       length: length, incomingStart: startedAt ?? 0,
                       usePhase: startedAt != nil, tempoRatio: ratio)
    }

    /// Near the end of a song, starts the next one on the other deck and fades over.
    private func startCrossfadeIfDue() {
        guard fade == nil, !stopsAfterCurrentItem, state == .playing, duration > 0, let next = queue.nextForAutoAdvance,
              shouldCrossfade(to: next) else { return }
        // With two measured grids, wait for the outgoing song's phrase boundary and start the incoming
        // song on its own first downbeat there. Without them, fall back to the plain time-based fade.
        var length = min(crossfadeDuration, duration / 2)
        var incomingStart: TimeInterval = 0
        var plan: MixPlan?
        if beatmatchEnabled, let current = queue.current,
           let outgoingGrid = Self.grid(for: current), let incomingGrid = Self.grid(for: next) {
            // The overlap spans the last whole phrase of the song (16 or 32 bars by default), so the incoming
            // song's first beat lands on the first bar of that phrase. Too late for a full phrase: fall back
            // to the last phrase boundary before the end.
            let bars = MixPlanner.phraseBars(for: outgoingGrid, preferred: mixPhraseBars)
            let candidate = MixPlanner.planPhrase(outgoing: outgoingGrid, incoming: incomingGrid,
                                                  at: currentTime, duration: duration, phraseBars: bars,
                                                  pitchMode: pitchMode)
                ?? MixPlanner.planFinalPhrase(outgoing: outgoingGrid, incoming: incomingGrid,
                                              at: currentTime, duration: duration, crossfade: crossfadeDuration,
                                              pitchMode: pitchMode)
            // The tick runs every 250 ms, so accept a boundary we just crossed.
            guard currentTime >= candidate.crossfadeStart - 0.13 else { return }
            plan = candidate
            length = candidate.crossfadeDuration
            incomingStart = candidate.incomingStart
        } else {
            guard duration - currentTime <= length else { return }
        }

        guard let decoder = try? Self.makeDecoder(for: next) else { return }
        // Seeking before play puts the incoming first beat at the fade start (no audible jump).
        let startedAt = Self.seekBeforePlaying(decoder, to: plan == nil ? nil : incomingStart)
        beginCrossfade(next: next, outgoing: deck, incoming: decks[1 - activeIndex], decoder: decoder,
                       length: length, incomingStart: startedAt ?? 0,
                       usePhase: plan != nil && startedAt != nil,
                       tempoRatio: matchRate(for: next))
    }

    /// Runs the overlap: starts the incoming deck, hands the queue over, then moves volumes and bass
    /// filters over length seconds. Shared by the end-of-song fade and Mix to Next Now.
    private func beginCrossfade(next: PlayableItem, outgoing: Deck, incoming: Deck,
                                decoder: any PCMDecoding, length: TimeInterval,
                                incomingStart: TimeInterval, usePhase: Bool, tempoRatio: Double?,
                                manual: Bool = false) {
        // Both songs' grids and positions, for the waveforms' beat alignment: kept only if the
        // incoming deck actually starts (below).
        let display = MixDisplay(outgoingGrid: queue.current.flatMap(Self.grid(for:)),
                                 incomingGrid: Self.grid(for: next),
                                 outgoingStart: currentTime, incomingStart: incomingStart,
                                 tempoRatio: tempoRatio ?? 1, startedAt: .now, length: length,
                                 rate: Double(rate))
        incoming.player.mainMixerNode.outputVolume = 0
        incoming.setGain(gain(for: next))
        fadeLength = length / Double(rate)
        if bassSwapEnabled {
            let start = BassSwap.cutoffs(progress: BassSwapTiming.progress(at: 0, fadeLength: fadeLength))
            outgoing.setFadeFilters(lowPass: start.outgoingLowPass, highPass: nil)
            incoming.setFadeFilters(lowPass: nil, highPass: start.incomingHighPass)
        }
        matchedTempo = tempoRatio != nil
        // The outgoing song holds whatever speed it has while the two are mixed; the incoming one is brought in
        // on the pitch fader, so its speed and pitch sit on the song playing.
        matchGlide?.cancel()
        if let tempoRatio { incoming.setMatchRate(Float(tempoRatio)) }
        NSLog("Groovelight: decks - outgoing at %.2f BPM (fader %.4f), incoming at %.2f BPM (fader %.4f), overlap %.1f s",
              (queue.current?.bpm ?? 0) * Double(outgoing.effectiveRate), outgoing.matchRate,
              (next.bpm ?? 0) * Double(incoming.effectiveRate), incoming.matchRate, length)
        do {
            try incoming.player.play(decoder)
        } catch {
            outgoing.setFadeFilters(lowPass: nil, highPass: nil)
            incoming.setFadeFilters(lowPass: nil, highPass: nil)
            return
        }
        mixDisplay = display
        // The incoming deck is now the current one.
        finishCurrentForReporting()
        queue.advanceAfterEnd()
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
        let realLength = length / Double(rate)
        let task = Task { [weak self] in
            // Progress follows the clock, not the number of sleeps: a busy main actor makes each
            // 50 ms tick late, and the fade must still last the length that was asked for.
            let clock = ContinuousClock()
            let started = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, !Task.isCancelled else { break }
                let elapsed = clock.now - started
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                let progress = min(seconds / realLength, 1)
                self.mixProgress = progress
                self.crossfader = fromSide + (1 - 2 * fromSide) * progress
                if self.bassSwapEnabled {
                    let cutoffs = BassSwap.cutoffs(progress: BassSwapTiming.progress(at: progress, fadeLength: realLength))
                    outgoing.setFadeFilters(lowPass: cutoffs.outgoingLowPass, highPass: nil)
                    incoming.setFadeFilters(lowPass: nil, highPass: cutoffs.incomingHighPass)
                }
                self.applyVolumes()
                if progress >= 1 { break }
            }
            self?.finishAutomaticFade()
        }
        fade = (outgoing, task)
    }

    /// The automatic fade's task ends here. A mix the user has taken over with the crossfader is not ended.
    private func finishAutomaticFade() {
        guard !isManualMix else { return }
        completeFade()
    }

    /// Ends a crossfade now (it finished, or the user acted): the outgoing deck stops, the current one is at full volume.
    private func completeFade() {
        guard let fade else { return }
        self.fade = nil
        isMixing = false
        isManualMix = false
        mixProgress = 0
        mixDisplay = nil
        fadeLength = 0
        fade.task.cancel()
        fade.outgoing.player.stop()
        fade.outgoing.levelTap.reset()
        fade.outgoing.setFadeFilters(lowPass: nil, highPass: nil)
        deck.setFadeFilters(lowPass: nil, highPass: nil)
        // The crossfader rests on the deck that plays now, and the other deck is silent.
        crossfader = activeIndex == 0 ? 0 : 1
        applyVolumes()
        deck.setRate(bitPerfect ? 1 : rate)
        if matchedTempo, !bitPerfect {
            // Keep the matched speed: the Auto Mix set holds one tempo, so the song stays at it
            // instead of easing back to its own tempo.
            NSLog("Groovelight: mix ended, %@ at %.2f BPM (matched set tempo)", queue.current?.title ?? "", masterTempo ?? queue.current?.bpm ?? 0)
        } else {
            deck.setMatchRate(nil)
            // The song plays at its own tempo: it becomes the master tempo for the next match.
            if let bpm = queue.current?.bpm, bpm > 0 {
                masterTempo = bpm
            }
            NSLog("Groovelight: mix ended, %@ at its own tempo", queue.current?.title ?? "")
        }
    }

    /// Eases a deck's pitch fader from `start` back to 1 over the glide time, so the song that came in
    /// returns to its own tempo the way a DJ eases the fader back.


    // MARK: - Bit-perfect output

    private func applyBitPerfect(wasOn: Bool) {
        applyEqualizer()
        for deck in decks {
            deck.setRate(bitPerfect ? 1 : rate)
            deck.setGain(bitPerfect ? nil : gain(for: queue.current))
        }
        completeFade()
        if bitPerfect {
            originalDeviceRate = device?.sampleRate
            deck.player.mainMixerNode.outputVolume = 1
            // The slider now shows the device's volume.
            if let deviceVolume = device?.volume {
                isSyncingDeviceVolume = true
                volume = deviceVolume
                isSyncingDeviceVolume = false
            }
        } else {
            deck.player.mainMixerNode.outputVolume = volume
            if let original = originalDeviceRate { device?.switchTo(sampleRate: original) }
            originalDeviceRate = nil
        }
        updateExclusiveAccess()
        refreshEnqueuedNext(force: true)
        // A song playing now moves to its own rate (or back) right away.
        if state == .playing, bitPerfect, let decoderRate = currentFileRate, abs(decoderRate - (device?.sampleRate ?? 0)) >= 1 {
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

    /// Switches the device to the decoder's rate, or the nearest rate above it the device supports.
    private func prepareDevice(for decoder: any PCMDecoding) {
        guard let device else { return }
        if !decoder.isOpen { try? decoder.open() }
        let rate = decoder.processingFormat.sampleRate
        guard rate > 0, abs(device.sampleRate - rate) >= 1 || device.bitDepth.map({ $0 < 24 }) == true else { return }
        let target = device.supports(sampleRate: rate) ? rate : Self.closestRate(to: rate, in: device.availableSampleRates)
        guard let target else { return }
        // Switching under a running engine would glitch: stop first (the song starts right after).
        player.stop()
        device.switchTo(sampleRate: target)
    }

    /// The lowest supported rate above `rate` (no information lost), else the highest one.
    static func closestRate(to rate: Double, in ranges: [ClosedRange<Double>]) -> Double? {
        let rates = ranges.map(\.lowerBound).sorted()
        return rates.first { $0 >= rate } ?? rates.last
    }

    /// Plays the current song again from where it was (after the device changed rate).
    private func restartCurrent() {
        let position = currentTime
        startCurrent()
        // The engine seeks once the decoder plays: retried from the ticker.
        if position > 0 { pendingStartTime = position }
    }

    private func updateExclusiveAccess() {
        device?.setExclusive(bitPerfect && exclusiveAccess)
    }

    /// Gives the device back (exclusive access) and its original rate, when the app quits.
    public func releaseOutputDevice() {
        device?.setExclusive(false)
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
        guard source === deck, let decoder, decoder != currentDecoder else { return }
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
        guard source === deck else { return }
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

    fileprivate func engineStateChanged(deck source: Deck, _ newState: AudioPlayer.PlaybackState) {
        guard source === deck else { return }
        switch newState {
        case .playing: state = .playing
        case .paused: state = .paused
        case .stopped: if queue.current == nil { state = .stopped }
        @unknown default: break
        }
    }

    fileprivate func engineError(_ error: Error) {
        lastError = error.localizedDescription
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
    let tapGate = TapGate()
    /// Recent loudness of this deck, for the two mini waveforms in the player bar.
    let levelTap = LevelTap()
    var bridge: DelegateBridge?

    init(index: Int, analyzer: SpectrumAnalyzer) {
        self.index = index
        timePitch.bypass = true
        varispeed.bypass = true
        gainNode.bypass = true
        fadeEQ.bands[0].filterType = .lowPass
        fadeEQ.bands[1].filterType = .highPass
        fadeEQ.bands[0].bypass = true
        fadeEQ.bands[1].bypass = true
        Self.installProcessing(on: player, chain: [timePitch, varispeed, gainNode, fadeEQ, equalizer.node], analyzer: analyzer,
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

    /// Puts the speed setting and the tempo match on the right nodes, bypassing each one at 1.
    ///
    /// Two resamplers run only when the speed setting and the pitch fader are both off 1 with key lock off: the time
    /// pitch node keeps the pitch while varispeed moves it, so they do different jobs and cannot be merged into one.
    /// With key lock on the match goes to the time pitch node and varispeed stays bypassed (one resampler).
    private func applyRate() {
        let match = matchRateValue.flatMap { $0 > 0 && abs($0 - 1) > 0.0005 ? $0 : nil }
        if keyLock {
            varispeed.rate = 1
            varispeed.bypass = true
            let combined = baseRate * (match ?? 1)
            timePitch.rate = combined
            timePitch.bypass = abs(combined - 1) <= 0.0005
        } else {
            timePitch.rate = baseRate
            timePitch.bypass = abs(baseRate - 1) <= 0.0005
            if let match {
                varispeed.rate = match
                varispeed.bypass = false
            } else {
                varispeed.rate = 1
                varispeed.bypass = true
            }
        }
    }

    /// The speed the deck is really running at: the chosen playback speed times the pitch fader.
    var effectiveRate: Float { (timePitch.bypass ? 1 : timePitch.rate) * (varispeed.bypass ? 1 : varispeed.rate) }
    /// Where the pitch fader stands (1: off).
    var matchRate: Float { varispeed.bypass ? 1 : varispeed.rate }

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

    var chain: [AVAudioNode] { [timePitch, gainNode, equalizer.node] }

    /// Seconds between the engine rendering a frame and it being heard: the processing nodes (bypassed or not, they
    /// keep their delay) and the output device with its buffers.
    var latency: TimeInterval {
        chain.reduce(0) { $0 + (($1 as? AVAudioUnit)?.latency ?? 0) } + player.outputNode.presentationLatency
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
        Task { @MainActor [weak self] in self?.owner?.engineError(error) }
    }
}
