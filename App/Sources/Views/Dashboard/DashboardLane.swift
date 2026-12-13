import AppKit
import BeatKit
import LibraryKit
import PlayerCore
import SwiftUI

/// Sizes shared by the dashboard's deck card.
enum DashboardMetrics {
    /// Keep the waveform labels aligned across both lanes.
    static let labelWidth: CGFloat = 132
    /// Height of one lane.
    static let laneHeight: CGFloat = 64
    static let overviewHeight: CGFloat = 26
}

/// A countdown in seconds ("12 s", "3 min 20 s").
func formatMixCountdown(_ seconds: TimeInterval) -> String {
    let whole = Int(max(0, seconds).rounded(.up))
    return whole < 60 ? "\(whole) s" : "\(whole / 60) min \(whole % 60) s"
}

/// Which of the dashboard's two lanes a deck is drawn in: the song playing now, or the one about to come in.
enum DeckRole {
    case outgoing, incoming

    func title(mixing: Bool) -> String {
        switch self {
        case .outgoing: mixing ? "Fading out" : "Current song"
        case .incoming: mixing ? "Fading in" : "Up next"
        }
    }
}

/// What one lane shows at a moment: which deck feeds it, where that deck is in its song, and where the mix falls.
struct DeckLane {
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

    @MainActor
    init(role: DeckRole, player: PlaybackController, date: Date, outgoingItem: PlayableItem?) {
        let mix = player.mixDisplay
        let elapsed = mix.map { date.timeIntervalSince($0.startedAt) } ?? 0
        let currentTime = player.estimatedTime(at: date)
        let currentRate = max(player.currentDeckRate, 0.01)
        switch role {
        case .outgoing:
            if let mix {
                item = outgoingItem ?? player.queue.history.last
                grid = mix.outgoingGrid
                time = mix.outgoingStart + elapsed * mix.rate
                rate = max(mix.rate, 0.01)
                mixOffset = -elapsed
                phraseStart = mix.phraseAligned && item?.usesPhraseGrid == true && player.current?.usesPhraseGrid == true
                    ? mix.outgoingGrid.map { mix.outgoingStart - $0.secondsPerPhrase } : nil
            } else {
                let currentGrid = player.current?.measuredGrid
                let plan = player.state == .playing ? player.plannedTransition(at: currentTime) : nil
                item = player.current
                grid = currentGrid
                time = currentTime
                rate = currentRate
                mixOffset = plan.map { ($0.outgoingStart - currentTime) / currentRate }
                phraseStart = player.current?.usesPhraseGrid == true && player.upcomingMixItem?.usesPhraseGrid == true
                    && plan?.phraseAligned == true
                    ? plan.flatMap { plan in currentGrid.map { plan.outgoingStart - $0.secondsPerPhrase } } : nil
            }
            incomingStart = nil
        case .incoming:
            let next = player.upcomingMixItem
            if let mix {
                item = player.current
                grid = mix.incomingGrid
                rate = max(mix.rate * mix.tempoRatio, 0.01)
                time = mix.incomingStart + elapsed * rate
                mixOffset = -elapsed
                incomingStart = mix.incomingStart
            } else {
                let plan = player.state == .playing ? player.plannedTransition(at: currentTime) : nil
                item = next
                grid = next?.measuredGrid
                if let plan {
                    // Not playing yet: it would be this far before its start, and lands on it when the mix begins.
                    let untilMix = (plan.outgoingStart - currentTime) / currentRate
                    rate = max(currentRate * plan.tempoRatio, 0.01)
                    time = plan.incomingStart - min(2, untilMix) * rate
                    mixOffset = untilMix
                    incomingStart = plan.incomingStart
                } else {
                    rate = currentRate
                    time = next?.firstKick ?? 0
                    mixOffset = nil
                    incomingStart = nil
                }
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

/// One of the dashboard's two lanes: a deck's levels drawn against its beat grid, with the mix marked on it.
struct DashboardLaneView: View {
    var role: DeckRole
    /// The song fading out while a mix runs (the deck card tracks it).
    var outgoingItem: PlayableItem?
    @State private var preview: (source: WaveformSource, wave: SourceWaveform)?
    @State private var waveform: SourceWaveform?
    @State private var waveformSource: WaveformSource?
    @State private var waveformError: String?
    @Environment(AppModel.self) private var model
    @Environment(ThemeStore.self) private var themes
    @Environment(\.displayScale) private var displayScale

    /// Points per second: a beat is about 14 points wide at 128 BPM whatever the window's width.
    private static let pointsPerSecond: CGFloat = 30
    /// How much of the lane lies before "now" (the rest shows the beats still to come).
    private static let pastFraction: CGFloat = 2.0 / 3.0

    var body: some View {
        let displayed = DeckLane(role: role, player: model.player, date: .now, outgoingItem: outgoingItem).item.map(WaveformSource.init)
        TimelineView(.animation(minimumInterval: 0.05, paused: model.player.state != .playing)) { timeline in
            let player = model.player
            let lane = DeckLane(role: role, player: player, date: timeline.date, outgoingItem: outgoingItem)
            let mix = player.mixDisplay
            let progress = mix.map { $0.progress(elapsed: timeline.date.timeIntervalSince($0.startedAt)) }
            HStack(spacing: 12) {
                label(lane)
                let source = lane.item.map(WaveformSource.init)
                let loaded = source == waveformSource ? waveform : nil
                let fullTrack = loaded ?? (source == preview?.source ? preview?.wave : nil)
                VStack(spacing: 3) {
                    if let fullTrack {
                        overview(lane, waveform: fullTrack, playing: role == .outgoing || mix != nil)
                            .frame(height: DashboardMetrics.overviewHeight)
                    } else if source != nil {
                        if let waveformError, source == waveformSource {
                            Text("Waveform unavailable").font(.caption).foregroundStyle(.secondary)
                                .frame(height: DashboardMetrics.overviewHeight)
                                .help(waveformError)
                        } else {
                            ProgressView("Reading waveform…").controlSize(.small)
                                .frame(height: DashboardMetrics.overviewHeight)
                        }
                    }
                    Canvas { context, size in
                        Self.draw(lane, role: role, waveform: loaded, tint: tint(progress: progress),
                                  size: size, displayScale: displayScale, context: &context)
                    }
                    .frame(height: DashboardMetrics.laneHeight)
                    .accessibilityHidden(true)
                }
            }
        }
        // A preview can arrive while the rolling lane decodes, without delaying or replacing its detail.
        .task(id: displayed, priority: .utility) {
            preview = nil
            guard let displayed, let wave = await displayed.cachedOverview(in: model.database),
                  !Task.isCancelled, displayed != waveformSource else { return }
            preview = (displayed, wave)
        }
        .task(id: displayed) {
            waveformSource = nil
            waveform = nil
            waveformError = nil
            guard let displayed else { return }
            do {
                let loaded = try await displayed.load()
                try Task.checkCancellation()
                waveform = loaded
            } catch {
                guard !Task.isCancelled else { return }
                waveformError = error.localizedDescription
            }
            preview = nil
            waveformSource = displayed
        }
    }

    /// The overview spans the source even when the deck starts at a later cue.
    /// Its outlined window matches the rolling beat grid immediately below.
    private func overview(_ lane: DeckLane, waveform: SourceWaveform, playing: Bool) -> some View {
        GeometryReader { geometry in
            let window = Self.timeWindow(lane, width: geometry.size.width, duration: waveform.duration)
            let transition = lane.incomingStart ?? lane.mixOffset.map { lane.time + $0 * lane.rate }
            TrackWaveformCanvas(wave: waveform, range: 0..<waveform.duration, grid: nil,
                                cue: lane.item?.firstKick, lastKick: lane.item?.lastKick,
                                selection: window.isEmpty ? nil : window, playhead: playing ? lane.time : nil,
                                tint: tint(progress: nil), mixPoint: transition)
        }
        .accessibilityElement()
        .accessibilityLabel("\(role.title(mixing: model.player.isMixing)) full waveform")
        .accessibilityValue(formatDuration(waveform.duration))
        .help("Whole track · the outlined section follows the beat grid below.")
    }

    private static func timeWindow(_ lane: DeckLane, width: CGFloat, duration: Double) -> Range<Double> {
        let span = max(width / pointsPerSecond, 12) * max(lane.rate, 0.01)
        let start = max(0, lane.time - span * pastFraction)
        let end = min(duration, lane.time + span * (1 - pastFraction))
        return start..<max(start, end)
    }

    private func label(_ lane: DeckLane) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(role.title(mixing: model.player.isMixing).uppercased())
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
        .help(lane.item?.title ?? "No song selected")
    }

    /// The lane's color: during a mix the song fading out dims while the one coming in brightens.
    private func tint(progress: Double?) -> Color {
        let theme = themes.current
        let color = role == .outgoing ? theme.waveformOutgoing : theme.waveformIncoming
        guard let progress else { return color }
        return color.opacity(role == .outgoing ? 1 - 0.4 * progress : 0.6 + 0.4 * progress)
    }

    private static func draw(_ lane: DeckLane, role: DeckRole, waveform: SourceWaveform?,
                             tint: Color, size: CGSize, displayScale: CGFloat, context: inout GraphicsContext) {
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

        if let waveform {
            let window = timeWindow(lane, width: size.width, duration: waveform.duration)
            if !window.isEmpty {
                let left = x(window.lowerBound)
                var trace = context
                trace.translateBy(x: left, y: 0)
                WaveformTrace.draw(waveform, range: window, tint: tint, detail: false,
                                   width: x(window.upperBound) - left, height: size.height,
                                   displayScale: displayScale, context: &trace)
            }
        }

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
                    let isBar = lane.item?.usesBarGrid == true && beat.isMultiple(of: grid.beatsPerBar)
                    let bar = Int((Double(beat) / Double(grid.beatsPerBar)).rounded(.down))
                    let isPhrase = lane.item?.usesPhraseGrid == true && isBar && (bar - grid.phraseStartBar).isMultiple(of: grid.barsPerPhrase)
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
                    text = "incoming cue"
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
