import PlayerCore
import SwiftUI

/// The two song waveforms and the current Auto Mix status.
struct DashboardDecksCard: View {
    @Environment(AppModel.self) private var model
    /// The song that was playing before the current one: the one fading out while a mix runs.
    @State private var outgoingItem: PlayableItem?

    var body: some View {
        let player = model.player
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Waveforms").dashboardCardTitle()
                Spacer()
                MixStatusPill()
            }
            DashboardLaneView(role: .outgoing, outgoingItem: outgoingItem)
            DashboardLaneView(role: .incoming, outgoingItem: outgoingItem)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 16))
        .onChange(of: player.current) { old, new in
            if old?.id != new?.id { outgoingItem = old }
        }
    }
}

/// What the player is doing about the next song: counting down to a mix, in the middle of one, or nothing planned.
private struct MixStatusPill: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.25, paused: model.player.state != .playing)) { timeline in
            let status = Self.status(of: model.player, at: timeline.date)
            Text(status.text)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(status.isActive ? Color.brand : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(status.isActive ? Color.brand.opacity(0.14) : Color.primary.opacity(0.06)))
                .help(status.isActive ? status.text : Self.whyNoMix(model.player))
        }
    }

    private static func status(of player: PlaybackController, at date: Date) -> (text: String, isActive: Bool) {
        let now = player.estimatedTime(at: date)
        if player.isMixing, let mix = player.mixDisplay {
            let elapsed = date.timeIntervalSince(mix.startedAt)
            let left = (1 - mix.progress(elapsed: elapsed)) * mix.length / max(mix.rate, 0.01)
            let action = mix.echoDelay != nil ? "Echo out" : (mix.phaseAligned ? "Beatmatched" : "Mixing")
            return ("\(action) · \(formatMixCountdown(left)) left", true)
        }
        guard player.isAutomixing else { return ("Auto Mix off", false) }
        if player.state == .playing,
           let start = player.pendingMixStart ?? player.plannedTransition(at: now)?.outgoingStart {
            let delay = (start - now) / max(player.currentDeckRate, 0.01)
            return ("Mix starts in \(formatMixCountdown(delay))", true)
        }
        return ("Auto Mix on", false)
    }

    private static func whyNoMix(_ player: PlaybackController) -> String {
        guard player.isAutomixing else { return "Turn on Auto Mix to blend the songs in your queue." }
        if player.stopsAfterCurrentItem { return "Playback will stop after this song." }
        guard player.state == .playing else { return "Start playback to mix your queue." }
        guard player.queue.nextForAutoAdvance != nil else { return "Nothing is queued next." }
        return "Auto Mix will choose the transition."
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