import PlayerCore
import SwiftUI

/// The dashboard's top card: both decks with their beat grids, and the crossfader between them.
struct DashboardDecksCard: View {
    @Environment(AppModel.self) private var model
    /// The level history of both decks, kept longer than the player's own.
    @State private var recorder = DeckLevelRecorder()
    /// The song that was playing before the current one: the one fading out while a mix runs.
    @State private var outgoingItem: PlayableItem?
    /// Why the crossfader did not move the last time it was dragged (nil: it moved).
    @State private var faderNote: String?

    var body: some View {
        let player = model.player
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Decks").dashboardCardTitle()
                Spacer()
                MixStatusPill()
            }
            DashboardLaneView(role: .outgoing, outgoingItem: outgoingItem, recorder: recorder)
            DashboardLaneView(role: .incoming, outgoingItem: outgoingItem, recorder: recorder)
            crossfader(player: player)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 16))
        .task { await recorder.run(player: player) }
        .onChange(of: player.current) { old, _ in outgoingItem = old }
    }

    /// A on the left, B on the right, each with the song its deck holds; the fader between them.
    private func crossfader(player: PlaybackController) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 12) {
                deckLabel("A", item: deckItem(0, player: player), alignment: .leading)
                Slider(value: Binding(get: { player.crossfader }, set: { move($0, player: player) }), in: 0...1)
                    .accessibilityLabel("Crossfader")
                    .help("Drag toward the other side to blend the next song in by hand. Dragging during an automatic mix takes it over.")
                deckLabel("B", item: deckItem(1, player: player), alignment: .trailing)
            }
            Text(faderNote ?? "Crossfader · drag it to blend the next song in by hand")
                .font(.caption)
                .foregroundStyle(faderNote == nil ? Color.secondary : Color.orange)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private func deckLabel(_ side: String, item: PlayableItem?, alignment: Alignment) -> some View {
        VStack(alignment: alignment == .leading ? .leading : .trailing, spacing: 1) {
            Text(side)
                .font(.system(size: 13, weight: .bold))
            Text(item?.title ?? "Not playing")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: DashboardMetrics.labelWidth, alignment: alignment)
    }

    /// The song a deck holds: the current one on the playing deck, the fading one on the other while a mix runs.
    private func deckItem(_ index: Int, player: PlaybackController) -> PlayableItem? {
        if player.isMixing {
            return index == player.activeDeckIndex ? player.current : outgoingItem ?? player.queue.history.last
        }
        return index == player.activeDeckIndex ? player.current : nil
    }

    /// Hands the fader to the player, and says why in plain words when it will not move.
    private func move(_ position: Double, player: PlaybackController) {
        player.setCrossfader(position)
        faderNote = abs(player.crossfader - position) > 0.01 ? Self.whyTheFaderStayed(player) : nil
    }

    private static func whyTheFaderStayed(_ player: PlaybackController) -> String {
        if player.bitPerfect { return "The crossfader needs normal output: turn off bit-perfect playback." }
        if player.state != .playing { return "Start playing to blend by hand." }
        guard let next = player.queue.nextForAutoAdvance, let current = player.current else {
            return "Add a song to the queue to blend into."
        }
        if !player.isAutomixing, current.albumKey != nil, current.albumKey == next.albumKey {
            return "These two songs are on the same album: turn on Auto Mix to blend them anyway."
        }
        return "The next song could not be started."
    }
}

/// What the player is doing about the next song: counting down to a mix, in the middle of one, or nothing planned.
private struct MixStatusPill: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.25, paused: model.player.state != .playing)) { timeline in
            let player = model.player
            let now = player.estimatedTime(at: timeline.date)
            let text: String
            let isActive: Bool
            if player.isMixing, let mix = player.mixDisplay {
                isActive = true
                if player.isManualMix {
                    text = "You're driving the mix"
                } else {
                    let elapsed = timeline.date.timeIntervalSince(mix.startedAt)
                    let left = (1 - mix.progress(elapsed: elapsed)) * mix.length / max(mix.rate, 0.01)
                    text = "Mixing · \(formatMixCountdown(left)) left"
                }
            } else if let plan = MixForecast.planned(for: player, at: now) {
                isActive = true
                text = "Mix starts in \(formatMixCountdown((plan.start - now) / max(player.currentDeckRate, 0.01)))"
            } else {
                isActive = false
                text = "No mix planned"
            }
            Text(text)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(isActive ? Color.brand : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(isActive ? Color.brand.opacity(0.14) : Color.primary.opacity(0.06)))
                .help(isActive ? text : Self.whyNoMix(player))
        }
    }

    private static func whyNoMix(_ player: PlaybackController) -> String {
        guard let current = player.current else { return "Nothing is playing." }
        guard let next = player.queue.nextForAutoAdvance else { return "Nothing is queued next." }
        if player.bitPerfect { return "Bit-perfect playback is on, so songs are not mixed." }
        if player.crossfadeDuration <= 0 {
            return player.isAutomixing
                ? "Auto Mix needs a mix length: turn Auto Mix off and on again here to set it up."
                : "Songs play one after another. Turn on Auto Mix to blend them."
        }
        if !player.isAutomixing, current.albumKey != nil, current.albumKey == next.albumKey {
            return "The next song is on the same album, so it follows without a mix."
        }
        if player.state != .playing { return "The mix starts when playback starts." }
        return "No mix is planned right now."
    }
}

extension View {
    /// The small upper-case heading of a dashboard card.
    func dashboardCardTitle() -> some View {
        textCase(.uppercase)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}