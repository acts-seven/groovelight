import BeatKit
import PlayerCore
import SwiftUI

/// Two tiny scrolling waveforms in the player bar, one per deck, drawn against their beat grids like a
/// DJ player: during a beat-matched mix the beats of both songs line up, so the sync is visible at a glance.
struct DeckWaveforms: View {
    @Environment(AppModel.self) private var model

    /// The player bar's compact lanes, or the large ones of the Now Playing view.
    var isLarge = false

    private var laneHeight: CGFloat { isLarge ? 28 : 9 }
    private var laneWidth: CGFloat { isLarge ? 120 : 58 }

    /// What one lane shows: the song's beat grid and where the deck is in it.
    private struct Lane {
        var grid: BeatGrid?
        var time: TimeInterval
        var rate: Double
        var tint: Color
        var opacity: Double
    }

    var body: some View {
        // Redraws while the music plays (and not at all while paused).
        TimelineView(.animation(minimumInterval: 0.05, paused: model.player.state != .playing)) { timeline in
            let player = model.player
            let active = player.activeDeckIndex
            let mix = player.mixDisplay
            let elapsed = mix.map { timeline.date.timeIntervalSince($0.startedAt) } ?? 0
            let progress = mix.map { $0.progress(elapsed: elapsed) }

            VStack(spacing: 2) {
                ForEach(0..<2, id: \.self) { index in
                    laneView(player.waveformHistory(deck: index),
                             lane: lane(for: index, active: active, mix: mix, elapsed: elapsed,
                                        progress: progress, player: player, date: timeline.date))
                }
            }
        }
        .frame(width: laneWidth, height: laneHeight * 2 + 2)
        .accessibilityHidden(true)
        .help("Both decks with their beats: aligned while a mix is beat-matched")
    }

    /// What a deck's lane shows: song time advances at the deck's playback rate (the incoming deck
    /// of a mix is pitched, the outgoing one is not).
    private func lane(for index: Int, active: Int, mix: MixDisplay?, elapsed: TimeInterval,
                      progress: Double?, player: PlaybackController, date: Date) -> Lane {
        let isActive = index == active
        if let mix, isActive {
            let rate = mix.rate * mix.tempoRatio
            return Lane(grid: mix.incomingGrid, time: mix.incomingStart + elapsed * rate,
                        rate: rate, tint: .brand, opacity: 0.45 + 0.55 * (progress ?? 1))
        } else if let mix {
            return Lane(grid: mix.outgoingGrid, time: mix.outgoingStart + elapsed * mix.rate,
                        rate: mix.rate, tint: .secondary, opacity: 0.9 - 0.6 * (progress ?? 1))
        } else if isActive {
            // The estimated time moves every frame; currentTime only every 250 ms.
            return Lane(grid: Self.grid(of: player.current), time: player.estimatedTime(at: date),
                        rate: player.currentDeckRate, tint: .brand, opacity: 1)
        }
        return Lane(grid: nil, time: 0, rate: 1, tint: .secondary, opacity: 0.3)
    }

    private static func grid(of item: PlayableItem?) -> BeatGrid? {
        guard let item, let bpm = item.bpm, bpm > 0, let phase = item.beatPhase else { return nil }
        return BeatGrid(bpm: bpm, firstBeat: phase, beatsPerBar: item.beatsPerBar ?? 4,
                        barsPerPhrase: item.barsPerPhrase ?? 8)
    }

    private func laneView(_ history: [(level: Float, seconds: Float)], lane: Lane) -> some View {
        Canvas { context, size in
            // The history packed into one column per point across the lane, keeping each column's peak.
            let envelope = WaveformEnvelope(samples: history, columns: Int(size.width))
            // One path for every bar, filled once: a single draw call instead of one per sample.
            var bars = Path()
            for (column, peak) in envelope.peaks.enumerated() where peak > 0 {
                let scaled = min(1, (Double(peak) * 7).squareRoot())
                let height = max(1, CGFloat(scaled) * size.height)
                bars.addRect(CGRect(x: CGFloat(column) + 0.1, y: (size.height - height) / 2,
                                    width: 0.8, height: height))
            }
            context.fill(bars, with: .color(lane.tint.opacity(0.9)))
            // Beat ticks, brighter on each bar's first beat: two songs in sync show aligned ticks.
            guard let grid = lane.grid, envelope.totalSeconds > 0.5, lane.rate > 0 else { return }
            let span = envelope.totalSeconds * lane.rate
            let oldest = lane.time - span
            let step = grid.secondsPerBeat
            var beat = Int(((oldest - grid.firstBeat) / step).rounded(.up))
            while grid.beatTime(beat) <= lane.time {
                let time = grid.beatTime(beat)
                let x = min(max(CGFloat(1 - (lane.time - time) / span) * size.width, 0), size.width)
                let isBar = ((beat % grid.beatsPerBar) + grid.beatsPerBar) % grid.beatsPerBar == 0
                let height = isBar ? size.height : size.height * 0.55
                let rect = CGRect(x: x - 0.5, y: (size.height - height) / 2, width: 1, height: height)
                context.fill(Path(rect), with: .color(lane.tint.opacity(isBar ? 0.55 : 0.25)))
                beat += 1
            }
        }
        .frame(width: laneWidth, height: laneHeight)
        .opacity(lane.opacity)
    }
}
