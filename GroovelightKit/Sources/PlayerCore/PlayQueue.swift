import BeatKit
import Foundation

/// Something the player can play. Kept independent of the library database.
public struct PlayableItem: Hashable, Sendable, Identifiable {
    public var id: Int64
    public var url: URL
    public var title: String
    public var artist: String
    public var album: String
    public var duration: TimeInterval
    public var artworkURL: URL?
    /// For a track of a CUE sheet: where it starts and ends in `url` (nil end: the end of the file), and the file's
    /// sample rate to turn times into frames.
    public var startTime: TimeInterval?
    public var endTime: TimeInterval?
    public var sampleRate: Double?
    /// Identifies the album (crossfade can skip songs that follow each other on one album).
    public var albumKey: String?
    /// Loudness gains in dB (ReplayGain tags, or measured), applied when volume normalization is on.
    public var trackGain: Double?
    public var albumGain: Double?
    /// Bits per sample of the file (nil for lossy formats), to tell whether the device takes them whole.
    public var bitDepth: Int?
    /// Beats per minute, when known, for a beat-matched crossfade.
    public var bpm: Double?
    /// Where the first beat falls, and the bar/phrase length: measured with Detect BPM (a BPM tag has no phase).
    public var beatPhase: TimeInterval?
    public var beatsPerBar: Int?
    public var barsPerPhrase: Int?
    /// Where the first kick is (seconds): the cue a DJ starts the song from, after any intro without one.
    public var firstKick: TimeInterval?
    public var lastKick: TimeInterval?
    public var beatConfidence: Double?
    public var downbeatConfidence: Double?
    public var gridStability: String?
    public var phraseStartBar: Int?
    public var gridLocked: Bool?
    public var openingVerifications: [OpeningVerification]?

    /// Only measured stable grids and explicit user corrections can drive phase sync.
    public var measuredGrid: BeatGrid? {
        let locked = gridLocked == true
        guard locked || (gridStability == "stable" && (beatConfidence ?? 0) >= 0.6),
              let bpm, bpm.isFinite, bpm > 0, let beatPhase, beatPhase.isFinite else { return nil }
        return BeatGrid(bpm: bpm, firstBeat: beatPhase, confidence: beatConfidence ?? 1,
                        beatsPerBar: beatsPerBar ?? 4, barsPerPhrase: barsPerPhrase ?? 8,
                        downbeatConfidence: downbeatConfidence, phraseStartBar: phraseStartBar ?? 0,
                        isLocked: locked)
    }

    /// The same queue entry: metadata or analysis may change, but its identity does not.
    /// A CUE track's start and end are part of the entry (tracks of one file share its URL).
    public func hasSameIdentity(as other: PlayableItem) -> Bool {
        id == other.id && url == other.url && startTime == other.startTime && endTime == other.endTime
    }

    public var usesBarGrid: Bool {
        measuredGrid != nil && (gridLocked == true || (downbeatConfidence ?? 0) >= 0.5)
    }

    public var usesPhraseGrid: Bool { usesBarGrid && (gridLocked == true || phraseStartBar != nil) }

    private var timingEvidence: OpeningVerification? {
        guard usesBarGrid, let grid = measuredGrid else { return nil }
        return openingVerifications?.first { evidence in
            guard evidence.isVerified, let trend = evidence.trackTrend, trend.verified,
                  trend.detectedEndpointChange != nil, evidence.trackBeatEvidence != nil else { return false }
            return abs(trend.firstSignedResidual) <= 0.015 && abs(trend.lastSignedResidual) <= 0.015 &&
                evidence.beatsPerBar == grid.beatsPerBar && abs(evidence.bpm - grid.bpm) < 0.000001
        }
    }

    var verifiesTrackTiming: Bool { gridLocked == true ? usesBarGrid : timingEvidence != nil }

    struct MixOpening {
        var cue: Double
        var phrase: Bool
        var durationLimit: Double
        var grid: BeatGrid
        var evidence: OpeningVerification?
    }

    /// Everything the phase check of one overlap needs, once both sources are located.
    private struct DepartureTiming {
        let grid: BeatGrid
        let opening: MixOpening
        let outgoing: TimingTrend
        let incoming: TimingTrend
        let outgoingRate: Double
        let incomingRate: Double
        let count: Int
        let marks: [Int?]
        let sampleRate: Double
        let incomingSampleRate: Double

        var uncertainty: Double { incoming.uncertainty / incomingRate + outgoing.uncertainty / outgoingRate }
        var precision: Double { 2 / (sampleRate * outgoingRate) + 2 / (incomingSampleRate * incomingRate) }

        // Residuals are measured against each source's own grid. On the render clock the two periods may also
        // differ, even after rate matching.
        func relative(_ input: Double, _ output: Double) -> Double {
            (opening.grid.secondsPerBeat / incomingRate - grid.secondsPerBeat / outgoingRate) * Double(count - 1)
                + input / incomingRate - output / outgoingRate
        }

        var startOffset: Double { incoming.firstSignedResidual / incomingRate - outgoing.firstSignedResidual / outgoingRate }
        var endOffset: Double { relative(incoming.lastSignedResidual, outgoing.lastSignedResidual) }

        /// A steady offset survives the drift checks: both ends of this actual pair must agree in output seconds.
        var verifies: Bool {
            guard let incomingChange = incoming.detectedEndpointChange,
                  let outgoingChange = outgoing.detectedEndpointChange else { return false }
            return max(abs(startOffset), abs(endOffset)) + precision <= 0.001
                && abs(relative(incoming.projectedDrift, outgoing.projectedDrift)) + uncertainty <= 0.001
                && abs(relative(incoming.firstToLastResidualChange, outgoing.firstToLastResidualChange)) + precision <= 0.001
                && abs(relative(incomingChange, outgoingChange)) + precision <= 0.001
        }
    }

    /// Locates the beats of an overlap and their measured attacks, or nil when the pair cannot be substantiated.
    private func departureTiming(at start: Double, length: Double, into opening: MixOpening,
                                 outgoingRate: Double, incomingRate: Double) -> DepartureTiming? {
        guard let grid = measuredGrid, outgoingRate > 0, incomingRate > 0 else { return nil }
        guard let track = timingEvidence?.trackBeatEvidence,
              let count = Int(exactly: ceil(length / grid.secondsPerBeat - 0.00001)),
              (2...OpeningVerification.bars * grid.beatsPerBar).contains(count),
              let first = Int(exactly: ((start - grid.firstBeat) / grid.secondsPerBeat).rounded()),
              abs(grid.beatTime(first) - start) <= 0.001 else { return nil }
        let (last, overflow) = first.addingReportingOverflow(count - 1)
        guard !overflow, let outgoing = track.trend(first: first, last: last, period: grid.secondsPerBeat,
                                                   beatsPerBar: grid.beatsPerBar),
              outgoing.verified else { return nil }
        let index = first - track.firstBeat
        let marks = Array(track.signedMicroseconds[index..<(index + count)])
        let absolute = marks.compactMap { $0.map { abs(Double($0)) } }.sorted()
        guard absolute.count * 8 >= count * 5,
              absolute[Int(ceil(Double(absolute.count) * 0.95)) - 1] <= 35_000,
              abs(outgoing.firstSignedResidual) <= 0.015, abs(outgoing.lastSignedResidual) <= 0.015 else { return nil }
        for quarter in 0..<4 {
            let block = marks[(quarter * count / 4)..<((quarter + 1) * count / 4)]
            let hits = block.compactMap { $0 }.sorted()
            guard !hits.isEmpty, hits.count * 2 >= block.count, abs(Double(hits[hits.count / 2])) <= 15_000 else { return nil }
        }
        guard let incomingTrack = opening.evidence?.trackBeatEvidence,
              let incomingFirst = Int(exactly: ((opening.cue - opening.grid.firstBeat) / opening.grid.secondsPerBeat).rounded()) else { return nil }
        let (incomingLast, incomingOverflow) = incomingFirst.addingReportingOverflow(count - 1)
        guard !incomingOverflow, let incoming = incomingTrack.trend(first: incomingFirst, last: incomingLast,
                period: opening.grid.secondsPerBeat, beatsPerBar: opening.grid.beatsPerBar),
              incoming.verified else { return nil }
        return DepartureTiming(grid: grid, opening: opening, outgoing: outgoing, incoming: incoming,
                               outgoingRate: outgoingRate, incomingRate: incomingRate, count: count, marks: marks,
                               sampleRate: track.sampleRate, incomingSampleRate: incomingTrack.sampleRate)
    }

    /// Independent attacks on the actual outgoing beats must support the proposed
    /// overlap. A steady but displaced grid, a silent outro, and a missed endpoint
    /// cannot substantiate a phase-aligned mix.
    func verifiesDeparture(at start: Double, length: Double, into opening: MixOpening,
                           outgoingRate: Double, incomingRate: Double) -> Bool {
        guard measuredGrid != nil else { return false }
        if measuredGrid?.isLocked == true { return true }
        if opening.grid.isLocked {
            return departureTiming(at: start, length: length, into: opening,
                                   outgoingRate: outgoingRate, incomingRate: incomingRate) != nil
        }
        return departureTiming(at: start, length: length, into: opening,
                               outgoingRate: outgoingRate, incomingRate: incomingRate)?.verifies ?? false
    }

    /// The incoming playback rate for this overlap: the plain rate when the whole overlap already verifies, or a
    /// small correction that rides a steady tempo drift so the end of the outgoing song stays in phase with the
    /// start of the incoming one. A DJ does this by ear; without it, a song whose grid drifts by its outro cannot
    /// be mixed even when its intro is perfect. Nil when no small correction makes the pair phase-accurate.
    func correctedDepartureRate(at start: Double, length: Double, into opening: MixOpening,
                                outgoingRate: Double, incomingRate: Double) -> Double? {
        guard measuredGrid != nil, outgoingRate > 0, incomingRate > 0 else { return nil }
        if measuredGrid?.isLocked == true { return incomingRate }
        guard let timing = departureTiming(at: start, length: length, into: opening,
                                           outgoingRate: outgoingRate, incomingRate: incomingRate) else { return nil }
        if timing.verifies { return incomingRate }
        guard !opening.grid.isLocked,
              let corrected = MixPlanner.driftCorrectedRate(
                outgoingPeriod: timing.grid.secondsPerBeat, outgoingLastResidual: timing.outgoing.lastSignedResidual,
                incomingPeriod: timing.opening.grid.secondsPerBeat, incomingLastResidual: timing.incoming.lastSignedResidual,
                outgoingRate: outgoingRate, beatCount: timing.count),
              verifiesDeparture(at: start, length: length, into: opening,
                                outgoingRate: outgoingRate, incomingRate: corrected) else { return nil }
        return corrected
    }
    /// The incoming grid and its opening evidence come from the same analysis. A
    /// different entry (even another downbeat of the same track) needs its own evidence.
    func verifiedOpening(cueAtFirstKick: Bool, preferPhrase: Bool) -> MixOpening? {
        guard usesBarGrid, let grid = measuredGrid else { return nil }
        let kick = firstKick.flatMap { cueAtFirstKick && $0.isFinite && $0 >= 0 && $0 < duration ? $0 : nil }
        for phrase in preferPhrase && usesPhraseGrid ? [true, false] : [false] {
            let cue = OpeningVerification.cue(grid: grid, firstKick: kick, phrase: phrase)
            guard cue.isFinite, cue >= 0, cue < duration else { continue }
            if grid.isLocked { return MixOpening(cue: cue, phrase: phrase, durationLimit: duration - cue, grid: grid, evidence: nil) }
            let beatCount = 16 * grid.beatsPerBar
            let span = Double(beatCount) * grid.secondsPerBeat
            guard duration - cue + 0.001 >= span else { continue }
            if var proof = openingVerifications?.first(where: {
                $0.isVerified && $0.openingTrend?.detectedEndpointChange != nil && $0.trackTrend?.detectedEndpointChange != nil &&
                $0.beatCount == beatCount && $0.beatsPerBar == grid.beatsPerBar &&
                abs($0.cue - cue) <= 0.001 && abs($0.bpm - grid.bpm) < 0.000001
            }) {
                if proof.trackBeatEvidence == nil, let method = proof.landmarkMethod {
                    proof.trackBeatEvidence = openingVerifications?.first {
                        $0.isVerified && $0.landmarkMethod == method && $0.bpm == proof.bpm &&
                        $0.beatsPerBar == proof.beatsPerBar && $0.trackBeatEvidence != nil
                    }?.trackBeatEvidence
                }
                guard proof.trackBeatEvidence != nil else { continue }
                return MixOpening(cue: cue, phrase: phrase, durationLimit: span, grid: grid, evidence: proof)
            }
        }
        return nil
    }

    /// Detected musical key, for harmonic "Mix this next" suggestions.
    public var musicalKey: MusicalKey?

    public init(id: Int64, url: URL, title: String, artist: String, album: String, duration: TimeInterval, artworkURL: URL? = nil,
                startTime: TimeInterval? = nil, endTime: TimeInterval? = nil, sampleRate: Double? = nil, albumKey: String? = nil,
                trackGain: Double? = nil, albumGain: Double? = nil, bitDepth: Int? = nil, bpm: Double? = nil,
                beatPhase: TimeInterval? = nil, beatsPerBar: Int? = nil, barsPerPhrase: Int? = nil,
                firstKick: TimeInterval? = nil, lastKick: TimeInterval? = nil, beatConfidence: Double? = nil, downbeatConfidence: Double? = nil,
                gridStability: String? = nil, phraseStartBar: Int? = nil, gridLocked: Bool? = nil,
                openingVerifications: [OpeningVerification]? = nil,
                musicalKey: MusicalKey? = nil) {
        self.id = id
        self.url = url
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.artworkURL = artworkURL
        self.startTime = startTime
        self.endTime = endTime
        self.sampleRate = sampleRate
        self.albumKey = albumKey
        self.trackGain = trackGain
        self.albumGain = albumGain
        self.bitDepth = bitDepth
        self.bpm = bpm
        self.beatPhase = beatPhase
        self.beatsPerBar = beatsPerBar
        self.barsPerPhrase = barsPerPhrase
        self.beatConfidence = beatConfidence
        self.downbeatConfidence = downbeatConfidence
        self.gridStability = gridStability
        self.phraseStartBar = phraseStartBar
        self.gridLocked = gridLocked
        self.openingVerifications = openingVerifications
        self.lastKick = lastKick
        self.firstKick = firstKick
        self.musicalKey = musicalKey
    }
}

public enum RepeatMode: String, Codable, CaseIterable, Sendable {
    case off, all, one
}

/// Ordered play queue with shuffle and repeat, plus an "Up Next" area for Play Next / Play Later.
public struct PlayQueue: Sendable {
    /// Compare within the same queue to avoid building full ID arrays for position-only saves.
    /// Metadata edits leave the saved IDs and ordering intact.
    public private(set) var snapshotRevision: UInt64 = 0
    /// Items in play order (already shuffled when shuffle is on).
    public private(set) var items: [PlayableItem] = []
    /// Original (unshuffled) order, used to restore when shuffle is turned off.
    private var originalOrder: [PlayableItem] = []
    public private(set) var currentIndex: Int? {
        didSet { if currentIndex != oldValue { snapshotRevision &+= 1 } }
    }
    public var repeatMode: RepeatMode = .off {
        didSet { if repeatMode != oldValue { snapshotRevision &+= 1 } }
    }
    public private(set) var isShuffled = false {
        didSet { if isShuffled != oldValue { snapshotRevision &+= 1 } }
    }

    public init() {}

    /// A corrected grid also belongs to copies in the original shuffle order.
    mutating func updateMetadata(_ item: PlayableItem) {
        for index in items.indices where items[index].id == item.id { items[index] = item }
        for index in originalOrder.indices where originalOrder[index].id == item.id { originalOrder[index] = item }
    }

    public var current: PlayableItem? {
        currentIndex.map { items[$0] }
    }

    /// Items after the current one, in order.
    public var upcoming: ArraySlice<PlayableItem> {
        guard let index = currentIndex else { return items[...] }
        return items[(index + 1)...]
    }

    public var history: ArraySlice<PlayableItem> {
        guard let index = currentIndex else { return [] }
        return items[..<index]
    }

    /// Replaces the queue and starts at `startIndex`.
    public mutating func set<G: RandomNumberGenerator>(_ newItems: [PlayableItem], startAt startIndex: Int, shuffle: Bool, using generator: inout G) {
        snapshotRevision &+= 1
        originalOrder = newItems
        isShuffled = shuffle
        guard !newItems.isEmpty else {
            items = []
            currentIndex = nil
            return
        }
        let start = min(max(startIndex, 0), newItems.count - 1)
        if shuffle {
            var rest = newItems
            let first = rest.remove(at: start)
            rest.shuffle(using: &generator)
            items = [first] + rest
            currentIndex = 0
        } else {
            items = newItems
            currentIndex = start
        }
    }

    public mutating func set(_ newItems: [PlayableItem], startAt startIndex: Int = 0, shuffle: Bool = false) {
        var generator = SystemRandomNumberGenerator()
        set(newItems, startAt: startIndex, shuffle: shuffle, using: &generator)
    }

    /// The item that should follow the current one when it ends naturally (used for gapless pre-enqueueing).
    public var nextForAutoAdvance: PlayableItem? {
        guard let index = currentIndex else { return nil }
        switch repeatMode {
        case .one: return items[index]
        case .all: return items.isEmpty ? nil : items[(index + 1) % items.count]
        case .off: return index + 1 < items.count ? items[index + 1] : nil
        }
    }

    /// Advances after the current item ended on its own.
    @discardableResult
    public mutating func advanceAfterEnd() -> PlayableItem? {
        guard let index = currentIndex else { return nil }
        switch repeatMode {
        case .one:
            return items[index]
        case .all:
            currentIndex = (index + 1) % items.count
        case .off:
            guard index + 1 < items.count else {
                currentIndex = nil
                return nil
            }
            currentIndex = index + 1
        }
        return current
    }

    private var skipIndex: Int? {
        guard let index = currentIndex else { return nil }
        if index + 1 < items.count { return index + 1 }
        return repeatMode == .off ? nil : 0
    }

    /// Next escapes Repeat One, including while a transition is being prepared.
    public var nextForSkip: PlayableItem? { skipIndex.map { items[$0] } }

    @discardableResult
    public mutating func skipForward() -> PlayableItem? {
        guard let skipIndex else { return nil }
        currentIndex = skipIndex
        return current
    }

    @discardableResult
    public mutating func skipBackward() -> PlayableItem? {
        guard let index = currentIndex else { return nil }
        if index > 0 {
            currentIndex = index - 1
        } else if repeatMode == .all, !items.isEmpty {
            currentIndex = items.count - 1
        }
        return current
    }

    public mutating func jump(to itemIndex: Int) -> PlayableItem? {
        guard items.indices.contains(itemIndex) else { return nil }
        currentIndex = itemIndex
        return current
    }

    /// Marks `item` as current if it is in the queue (used when the engine reports a gapless transition).
    public mutating func syncCurrent(to item: PlayableItem) {
        if let index = currentIndex, items[index] == item { return }
        if let index = currentIndex, index + 1 < items.count, items[index + 1] == item {
            currentIndex = index + 1
        } else if let index = items.firstIndex(of: item) {
            currentIndex = index
        }
    }

    public mutating func playNext(_ newItems: [PlayableItem]) {
        if !newItems.isEmpty { snapshotRevision &+= 1 }
        let insertAt = (currentIndex ?? -1) + 1
        items.insert(contentsOf: newItems, at: insertAt)
        originalOrder.append(contentsOf: newItems)
        if currentIndex == nil, !items.isEmpty { currentIndex = 0 }
    }

    public mutating func playLater(_ newItems: [PlayableItem]) {
        if !newItems.isEmpty { snapshotRevision &+= 1 }
        items.append(contentsOf: newItems)
        originalOrder.append(contentsOf: newItems)
        if currentIndex == nil, !items.isEmpty { currentIndex = 0 }
    }

    /// Removes everything waiting after the song playing (Up Next); the playing song and what came before stay.
    public mutating func removeUpcoming() {
        guard let index = currentIndex, index + 1 < items.count else { return }
        snapshotRevision &+= 1
        let removed = Set(items[(index + 1)...])
        items.removeSubrange((index + 1)...)
        originalOrder.removeAll { removed.contains($0) }
    }

    public mutating func remove(at itemIndex: Int) {
        guard items.indices.contains(itemIndex), itemIndex != currentIndex else { return }
        snapshotRevision &+= 1
        let removed = items.remove(at: itemIndex)
        if let original = originalOrder.firstIndex(of: removed) { originalOrder.remove(at: original) }
        if let index = currentIndex, itemIndex < index { currentIndex = index - 1 }
    }

    public mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty else { return }
        snapshotRevision &+= 1
        items.move(fromOffsets: source, toOffset: destination)
        // Follow the actual occurrence even if the same song appears in history.
        guard let index = currentIndex else { return }
        let insertion = destination - source.count(in: 0..<destination)
        let before = source.count(in: 0..<index)
        if source.contains(index) {
            currentIndex = insertion + before
        } else {
            let remaining = index - before
            currentIndex = remaining < insertion ? remaining : remaining + source.count
        }
    }

    public mutating func setShuffle<G: RandomNumberGenerator>(_ enabled: Bool, using generator: inout G) {
        guard enabled != isShuffled else { return }
        isShuffled = enabled
        let current = self.current
        if enabled {
            var rest = upcoming.map { $0 }
            rest.shuffle(using: &generator)
            items = history.map { $0 } + (current.map { [$0] } ?? []) + rest
        } else {
            items = originalOrder
            if let current { currentIndex = items.firstIndex(of: current) }
        }
    }

    public mutating func setShuffle(_ enabled: Bool) {
        var generator = SystemRandomNumberGenerator()
        setShuffle(enabled, using: &generator)
    }

    /// The queue by item ids, to save across launches.
    public struct Snapshot: Codable, Equatable, Sendable {
        public var itemIds: [Int64]
        /// Unshuffled order (restored when shuffle is turned off).
        public var originalIds: [Int64]
        public var currentIndex: Int?
        public var isShuffled: Bool
        public var repeatMode: RepeatMode
    }

    public var snapshot: Snapshot {
        Snapshot(itemIds: items.map(\.id), originalIds: originalOrder.map(\.id), currentIndex: currentIndex,
                 isShuffled: isShuffled, repeatMode: repeatMode)
    }

    /// Rebuilds a saved queue from the items still available (songs removed since are dropped; when the current one
    /// is gone, the next remaining one becomes current).
    public mutating func restore(_ snapshot: Snapshot, items available: [Int64: PlayableItem]) {
        snapshotRevision &+= 1
        var current: Int?
        var restored: [PlayableItem] = []
        restored.reserveCapacity(snapshot.itemIds.count)
        for (index, id) in snapshot.itemIds.enumerated() {
            guard let item = available[id] else { continue }
            if current == nil, let saved = snapshot.currentIndex, index >= saved { current = restored.count }
            restored.append(item)
        }
        items = restored
        // Most queues share the same order. Let the two arrays share storage until an edit.
        originalOrder = snapshot.originalIds == snapshot.itemIds ? restored : snapshot.originalIds.compactMap { available[$0] }
        currentIndex = restored.isEmpty ? nil : min(current ?? 0, restored.count - 1)
        isShuffled = snapshot.isShuffled
        repeatMode = snapshot.repeatMode
    }

    public mutating func clear() {
        snapshotRevision &+= 1
        items = []
        originalOrder = []
        currentIndex = nil
    }
}

extension Array {
    mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.map { self[$0] }
        let adjustedDestination = destination - source.filter { $0 < destination }.count
        for index in source.sorted(by: >) { remove(at: index) }
        insert(contentsOf: moving, at: Swift.min(Swift.max(adjustedDestination, 0), count))
    }
}
