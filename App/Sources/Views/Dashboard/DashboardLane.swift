import AppKit
import BeatKit
import PlayerCore
import SwiftUI

/// Sizes shared by the dashboard's deck card.
enum DashboardMetrics {
    /// Width of the column that names a lane or a deck, so the lanes and the crossfader line up.
    static let labelWidth: CGFloat = 132
    /// Height of one lane.
    static let laneHeight: CGFloat = 64
}

/// A countdown in seconds ("12 s", "3 min 20 s").
func formatMixCountdown(_ seconds: TimeInterval) -> String {
    let whole = Int(max(0, seconds).rounded(.up))
    return whole < 60 ? "\(whole) s" : "\(whole / 60) min \(whole % 60) s"
}

/// Which of the dashboard's two lanes a deck is drawn in: the song playing now, or the one about to come in.
enum DeckRole {
    case outgoing, incoming

    var title: String { self == .outgoing ? "Outgoing" : "Incoming" }

    var help: String {
        self == .outgoing ? "The song playing now: it fades out when the mix starts."
                          : "The next song: it fades in when the mix starts."
    }
}

/// What one lane shows at a moment: which deck feeds it, where that deck is in its song, and where the mix falls.
struct DeckLane {
    /// Which deck's level history feeds the lane (0 is A, 1 is B).
    var deck: Int
    var item: PlayableItem?
    var grid: BeatGrid?
    /// The deck's song time now, and how fast it moves (song seconds per real second).
    var time: TimeInterval
    var rate: Double
    /// Real seconds until the mix starts (negative: it started that long ago). Nil when no mix is planned or running.
    var mixOffset: TimeInterval?
    /// In the incoming lane: the song time the incoming deck has when the mix starts (one of its phrase boundaries).
    var incomingStart: TimeInterval?
    /// In the outgoing lane: where the phrase before the mix begins, in the outgoing song.
    var phraseStart: TimeInterval?
    /// Whether the lane's deck is playing right now.
    var isPlaying: Bool

    @MainActor
    init(role: DeckRole, player: PlaybackController, date: Date, outgoingItem: PlayableItem?) {
        let mix = player.mixDisplay
        let elapsed = mix.map { date.timeIntervalSince($0.startedAt) } ?? 0
        let currentTime = player.estimatedTime(at: date)
        let currentRate = max(player.currentDeckRate, 0.01)
        switch role {
        case .outgoing:
            if let mix {
                deck = 1 - player.activeDeckIndex
                item = outgoingItem ?? player.queue.history.last
                grid = mix.outgoingGrid
                time = mix.outgoingStart + elapsed * mix.rate
                rate = max(mix.rate, 0.01)
                mixOffset = -elapsed
                phraseStart = mix.outgoingGrid.map { mix.outgoingStart - $0.secondsPerPhrase }
                isPlaying = true
            } else {
                let currentGrid = MixForecast.grid(of: player.current)
                let plan = MixForecast.planned(for: player, at: currentTime)
                deck = player.activeDeckIndex
                item = player.current
                grid = currentGrid
                time = currentTime
                rate = currentRate
                mixOffset = plan.map { ($0.start - currentTime) / currentRate }
                phraseStart = plan.flatMap { plan in currentGrid.map { plan.start - $0.secondsPerPhrase } }
                isPlaying = player.state == .playing
            }
            incomingStart = nil
        case .incoming:
            let next = player.queue.nextForAutoAdvance
            if let mix {
                deck = player.activeDeckIndex
                item = player.current
                grid = mix.incomingGrid
                rate = max(mix.rate * mix.tempoRatio, 0.01)
                time = mix.incomingStart + elapsed * rate
                mixOffset = -elapsed
                incomingStart = mix.incomingStart
                isPlaying = true
            } else {
                let plan = MixForecast.planned(for: player, at: currentTime)
                deck = 1 - player.activeDeckIndex
                item = next
                grid = MixForecast.grid(of: next)
                if let plan {
                    // Not playing yet: it would be this far before its start, and lands on it when the mix begins.
                    let untilMix = (plan.start - currentTime) / currentRate
                    rate = max(currentRate * plan.tempoRatio, 0.01)
                    time = plan.incomingStart - untilMix * rate
                    mixOffset = untilMix
                    incomingStart = plan.incomingStart
                } else {
                    rate = currentRate
                    time = 0
                    mixOffset = nil
                    incomingStart = nil
                }
                isPlaying = false
            }
            phraseStart = nil
        }
    }

    /// "128 BPM · 8A", or what is missing when the song has not been measured.
    var details: String {
        guard let item else { return "—" }
        var parts: [String] = []
        if let bpm = item.bpm, bpm > 0 { parts.append("\(dashboardTempoText(bpm)) BPM") }
        if let key = item.musicalKey { parts.append(key.camelot) }
        return parts.isEmpty ? "Tempo not measured" : parts.joined(separator: " · ")
    }
}

/// The end-of-song mix the player is about to start by itself. The engine only exposes a mix once it is running,
/// so the dashboard works the plan out from the same public pieces the engine plans with (MixPlanner, BeatGrid).
struct MixForecast: Equatable {
    /// Song time in the current (outgoing) song where the mix begins.
    var start: TimeInterval
    /// Where the incoming song starts: its first phrase boundary.
    var incomingStart: TimeInterval
    /// The rate the incoming deck is pitched to, so its beats match the outgoing song's.
    var tempoRatio: Double
    /// How long the overlap lasts, in song seconds.
    var length: TimeInterval

    /// A song's measured beat grid (a BPM tag alone has no phase, so it cannot line two songs up).
    static func grid(of item: PlayableItem?) -> BeatGrid? {
        guard let item, let bpm = item.bpm, bpm > 0, let phase = item.beatPhase else { return nil }
        return BeatGrid(bpm: bpm, firstBeat: phase, beatsPerBar: item.beatsPerBar ?? 4,
                        barsPerPhrase: item.barsPerPhrase ?? 8)
    }

    /// The mix the engine will start when the song gets near its end, or nil when it will not
    /// (nothing playing, no next song, no fade length, the two songs may not be mixed, or a mix is already running).
    @MainActor
    static func planned(for player: PlaybackController, at time: TimeInterval) -> MixForecast? {
        guard player.state == .playing, !player.isMixing, player.crossfadeDuration > 0,
              let current = player.current, let next = player.queue.nextForAutoAdvance,
              canMix(player, current, next) else { return nil }
        if player.beatmatchEnabled, let outgoing = grid(of: current), let incoming = grid(of: next) {
            // The engine overlaps the last whole phrase (player.mixPhraseBars bars): mirror that here, so
            // the countdown and the marker land where the mix will.
            let bars = MixPlanner.phraseBars(for: outgoing, preferred: player.mixPhraseBars)
            let plan = MixPlanner.planPhrase(outgoing: outgoing, incoming: incoming, at: time,
                                             duration: player.duration, phraseBars: bars)
                ?? MixPlanner.planFinalPhrase(outgoing: outgoing, incoming: incoming, at: time,
                                              duration: player.duration, crossfade: player.crossfadeDuration)
            return MixForecast(start: plan.crossfadeStart, incomingStart: plan.incomingStart,
                               tempoRatio: plan.tempoRatio, length: plan.crossfadeDuration)
        }
        // No measured grids: the plain time-based fade, pitched from BPM tags alone.
        let length = min(player.crossfadeDuration, player.duration / 2)
        guard player.duration - time > length else { return nil }
        var ratio = 1.0
        if player.beatmatchEnabled, let outgoing = current.bpm, let incoming = next.bpm, outgoing > 0, incoming > 0 {
            ratio = MixPlanner.tempoRatio(outgoing: outgoing, incoming: incoming)
        }
        return MixForecast(start: player.duration - length, incomingStart: 0, tempoRatio: ratio, length: length)
    }

    /// Whether the engine would blend these two songs (it keeps the rule to itself; this is the same one).
    @MainActor
    private static func canMix(_ player: PlaybackController, _ current: PlayableItem, _ next: PlayableItem) -> Bool {
        guard !player.bitPerfect, next != current else { return false }
        if player.crossfadeSkipsSameAlbum, !player.isAutomixing, let album = current.albumKey, album == next.albumKey {
            return false
        }
        return true
    }
}

/// Keeps a longer level history of both decks than the player's own (which only covers about a second and a half),
/// so a lane can show a whole phrase and where the mix falls in it.
@MainActor
final class DeckLevelRecorder {
    struct Sample {
        /// Song time of the deck when the sample ended.
        var time: TimeInterval
        var level: Float
    }

    /// Long enough for the widest lane's past.
    private static let keepSeconds = 45.0

    private var samples: [[Sample]] = [[], []]
    /// Seconds of level history already recorded per deck, to tell which samples are new.
    private var recorded: [Double] = [0, 0]

    func samples(deck: Int) -> [Sample] { samples[deck] }

    /// Polls both decks while the view is on screen.
    func run(player: PlaybackController) async {
        while !Task.isCancelled {
            record(player: player, date: .now)
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func record(player: PlaybackController, date: Date) {
        guard player.state == .playing else { return }
        let mix = player.mixDisplay
        let elapsed = mix.map { date.timeIntervalSince($0.startedAt) } ?? 0
        for deck in 0...1 {
            if let mix {
                if deck == player.activeDeckIndex {
                    append(player.waveformHistory(deck: deck), deck: deck,
                           endTime: mix.incomingStart + elapsed * mix.rate * mix.tempoRatio,
                           rate: mix.rate * mix.tempoRatio)
                } else {
                    append(player.waveformHistory(deck: deck), deck: deck,
                           endTime: mix.outgoingStart + elapsed * mix.rate, rate: mix.rate)
                }
            } else if deck == player.activeDeckIndex {
                append(player.waveformHistory(deck: deck), deck: deck,
                       endTime: player.estimatedTime(at: date), rate: player.currentDeckRate)
            } else {
                // A deck that plays nothing: forget what it last played, so the next mix does not show it.
                samples[deck] = []
                recorded[deck] = 0
            }
        }
    }

    /// Adds the samples that arrived since the last poll, newest last, each stamped with the deck's song time.
    private func append(_ history: [(level: Float, seconds: Float)], deck: Int, endTime: TimeInterval, rate: Double) {
        guard !history.isEmpty else { return }
        let total = history.reduce(0.0) { $0 + Double(max(0, $1.seconds)) }
        // The engine cleared this deck's history (a seek, a stop, a new mix): start again.
        if total < recorded[deck] - 0.001 {
            samples[deck] = []
            recorded[deck] = 0
        }
        // Song time jumped back: another song started on this deck without a break in the levels.
        if let last = samples[deck].last?.time, endTime < last - 1 {
            samples[deck] = []
        }
        var newSeconds = total - recorded[deck]
        guard newSeconds > 0.0005 else { return }
        let step = max(rate, 0.01)
        var end = endTime
        var fresh: [Sample] = []
        for sample in history.reversed() {
            guard newSeconds > 0.0005 else { break }
            fresh.append(Sample(time: end, level: sample.level))
            let seconds = Double(max(0, sample.seconds))
            end -= seconds * step
            newSeconds -= seconds
        }
        samples[deck].append(contentsOf: fresh.reversed())
        recorded[deck] = total
        let oldest = endTime - Self.keepSeconds * step
        if let first = samples[deck].first?.time, first < oldest {
            samples[deck].removeAll { $0.time < oldest }
        }
    }
}

/// One of the dashboard's two lanes: a deck's levels drawn against its beat grid, with the mix marked on it.
struct DashboardLaneView: View {
    var role: DeckRole
    /// The song fading out while a mix runs (the deck card tracks it).
    var outgoingItem: PlayableItem?
    var recorder: DeckLevelRecorder
    @Environment(AppModel.self) private var model
    @Environment(ThemeStore.self) private var themes

    /// Points per second: a beat is about 14 points wide at 128 BPM whatever the window's width.
    private static let pointsPerSecond: CGFloat = 30
    /// How much of the lane lies before "now" (the rest shows the beats still to come).
    private static let pastFraction: CGFloat = 2.0 / 3.0

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: model.player.state != .playing)) { timeline in
            let player = model.player
            let lane = DeckLane(role: role, player: player, date: timeline.date, outgoingItem: outgoingItem)
            let mix = player.mixDisplay
            let progress = mix.map { $0.progress(elapsed: timeline.date.timeIntervalSince($0.startedAt)) }
            HStack(spacing: 12) {
                label(lane)
                Canvas { context, size in
                    Self.draw(lane, role: role, samples: recorder.samples(deck: lane.deck),
                              tint: tint(progress: progress), size: size, context: &context)
                }
                .frame(height: DashboardMetrics.laneHeight)
                .accessibilityHidden(true)
            }
        }
    }

    private func label(_ lane: DeckLane) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(role.title.uppercased())
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
            Text(lane.item?.title ?? (role == .outgoing ? "Nothing playing" : "Nothing queued"))
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
            Text(lane.details)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: DashboardMetrics.labelWidth, alignment: .leading)
        .help(role.help)
    }

    /// The lane's color: during a mix the song fading out dims while the one coming in brightens.
    private func tint(progress: Double?) -> Color {
        let theme = themes.current
        let color = role == .outgoing ? theme.waveformOutgoing : theme.waveformIncoming
        guard let progress else { return color }
        return color.opacity(role == .outgoing ? 1 - 0.4 * progress : 0.6 + 0.4 * progress)
    }

    private static func draw(_ lane: DeckLane, role: DeckRole, samples: [DeckLevelRecorder.Sample],
                             tint: Color, size: CGSize, context: inout GraphicsContext) {
        guard size.width > 2, size.height > 2 else { return }
        let total = max(size.width / pointsPerSecond, 12)
        let scale = size.width / total
        let nowX = size.width * pastFraction
        let rate = max(lane.rate, 0.01)
        func x(_ songTime: TimeInterval) -> CGFloat { nowX + CGFloat((songTime - lane.time) / rate) * scale }

        let bounds = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 8)
        context.fill(bounds, with: .color(.primary.opacity(0.06)))
        context.clip(to: bounds)
        // What has not been played yet reads a shade lighter, so "now" is obvious.
        context.fill(Path(CGRect(x: nowX, y: 0, width: size.width - nowX, height: size.height)),
                     with: .color(.primary.opacity(0.05)))

        // Levels: one bar per point, keeping the loudest sample that falls in it.
        var peaks = [Float](repeating: 0, count: Int(size.width) + 1)
        for sample in samples {
            let column = Int(x(sample.time))
            if column >= 0, column < peaks.count { peaks[column] = max(peaks[column], sample.level) }
        }
        var bars = Path()
        for (column, peak) in peaks.enumerated() where peak > 0 {
            let scaled = min(1, (Double(peak) * 7).squareRoot())
            let height = max(1, CGFloat(scaled) * (size.height - 6))
            bars.addRect(CGRect(x: CGFloat(column), y: (size.height - height) / 2, width: 1, height: height))
        }
        context.fill(bars, with: .color(tint.opacity(0.9)))

        // Beat ticks from the grid: brighter on each bar's first beat, strongest on a phrase's first bar.
        // Two songs in sync show aligned ticks.
        if let grid = lane.grid, grid.secondsPerBeat.isFinite, grid.secondsPerBeat > 0 {
            let from = lane.incomingStart ?? 0
            let oldest = lane.time - (nowX / scale) * rate
            let newest = lane.time + ((size.width - nowX) / scale) * rate
            var beat = Int(((oldest - grid.firstBeat) / grid.secondsPerBeat).rounded(.down))
            var drawn = 0
            while grid.beatTime(beat) <= newest, drawn < 600 {
                let songTime = grid.beatTime(beat)
                let px = x(songTime)
                if songTime >= from - 0.001, px >= 0, px <= size.width {
                    let isBar = ((beat % grid.beatsPerBar) + grid.beatsPerBar) % grid.beatsPerBar == 0
                    let bar = Int((Double(beat) / Double(grid.beatsPerBar)).rounded(.down))
                    let isPhrase = isBar && ((bar % grid.barsPerPhrase) + grid.barsPerPhrase) % grid.barsPerPhrase == 0
                    let height = isBar ? size.height : size.height * 0.5
                    // Beats still to come are dimmer than the ones that have been played.
                    let opacity = (isPhrase ? 0.9 : isBar ? 0.55 : 0.25) * (px > nowX ? 0.6 : 1)
                    context.fill(Path(CGRect(x: px - 0.5, y: (size.height - height) / 2, width: isPhrase ? 1.5 : 1, height: height)),
                                 with: .color(tint.opacity(opacity)))
                    drawn += 1
                }
                beat += 1
            }
        }

        // The phrase before the mix: the bars a DJ mixes on.
        if role == .outgoing, let phraseStart = lane.phraseStart, let offset = lane.mixOffset {
            let startX = x(phraseStart)
            let endX = nowX + CGFloat(offset) * scale
            if startX >= 0, endX <= size.width, endX - startX >= 70 {
                let y = size.height - 5
                var bracket = Path()
                bracket.move(to: CGPoint(x: startX, y: y - 4))
                bracket.addLine(to: CGPoint(x: startX, y: y))
                bracket.addLine(to: CGPoint(x: endX, y: y))
                bracket.addLine(to: CGPoint(x: endX, y: y - 4))
                context.stroke(bracket, with: .color(.secondary), lineWidth: 1)
                context.draw(Text("last phrase").font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary),
                             at: CGPoint(x: (startX + endX) / 2, y: y - 2), anchor: .bottom)
            }
        }

        // Where the mix starts (and, in the incoming lane, where its first beat lands).
        if let offset = lane.mixOffset {
            let markerX = nowX + CGFloat(offset) * scale
            if markerX >= 0, markerX <= size.width {
                var line = Path()
                line.move(to: CGPoint(x: markerX, y: 0))
                line.addLine(to: CGPoint(x: markerX, y: size.height))
                context.stroke(line, with: .color(.brand), lineWidth: 1.5)
                let text: String
                if role == .outgoing {
                    text = offset > 0 ? "mix starts in \(formatMixCountdown(offset))" : "mix started"
                } else {
                    text = lane.grid == nil ? "starts here" : "beat 1 lands here"
                }
                tag(text, beside: markerX, top: role == .outgoing, size: size, context: &context)
            } else if markerX < 0, role == .outgoing {
                // The mix began before the lane's left edge: keep saying so at the edge.
                tag("mix started", beside: 0, top: true, size: size, context: &context)
            }
        }

        var now = Path()
        now.move(to: CGPoint(x: nowX, y: 0))
        now.addLine(to: CGPoint(x: nowX, y: size.height))
        context.stroke(now, with: .color(.primary.opacity(0.3)), lineWidth: 1)
    }

    /// A small label just left of a marker, on a readable backing.
    private static func tag(_ text: String, beside markerX: CGFloat, top: Bool, size: CGSize, context: inout GraphicsContext) {
        let resolved = context.resolve(Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.brand))
        let textSize = resolved.measure(in: CGSize(width: size.width, height: 40))
        let width = textSize.width + 10
        let height = textSize.height + 2
        let left = min(max(markerX - width - 4, 2), max(2, size.width - width - 2))
        let y = top ? 3 : size.height - height - 3
        context.fill(Path(roundedRect: CGRect(x: left, y: y, width: width, height: height), cornerRadius: 4),
                     with: .color(Color(nsColor: .windowBackgroundColor).opacity(0.85)))
        context.draw(resolved, at: CGPoint(x: left + width / 2, y: y + height / 2), anchor: .center)
    }
}