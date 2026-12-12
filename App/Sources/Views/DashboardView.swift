import LibraryKit
import PlayerCore
import SwiftUI

/// A tempo as a DJ reads it: 126.02 when the measurement has decimals, 126 when it does not.
func dashboardTempoText(_ bpm: Double) -> String {
    let rounded = bpm.rounded()
    return abs(bpm - rounded) < 0.005 ? String(Int(rounded)) : String(format: "%.2f", bpm)
}

/// Everything about playing music on one screen: both decks and the crossfader, the song and the volume,
/// Auto Mix and the queue, the beat tools, the output and the library.
struct DashboardView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                DashboardDecksCard()
                DashboardNowPlayingCard()
                HStack(alignment: .top, spacing: 16) {
                    DashboardAutoMixCard()
                    DashboardMixQueueCard()
                }
                HStack(alignment: .top, spacing: 16) {
                    DashboardBeatToolsCard()
                    DashboardOutputCard()
                }
                DashboardLibraryCard()
            }
            .padding(20)
            .frame(maxWidth: 1200)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Dashboard")
    }
}

/// NOW PLAYING: the song, the transport, the master volume and what is known about the song.
struct DashboardNowPlayingCard: View {
    @Environment(AppModel.self) private var model
    /// The library's own row for the song (its genre is not part of what the player plays).
    @State private var track: Track?

    var body: some View {
        let player = model.player
        let item = player.current
        DashboardCard(title: "Now Playing") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item?.title ?? "Not Playing")
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(1)
                        Text(item.map { "\($0.artist) — \($0.album)" } ?? "Choose a song to start")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 14) {
                        BarButton(systemImage: "backward.fill", help: "Previous" + model.shortcuts.hint(.previous), size: 17) {
                            player.previous()
                        }
                        BarButton(systemImage: player.state == .playing ? "pause.fill" : "play.fill",
                                  help: player.state == .playing ? "Pause" : "Play", size: 24) {
                            player.togglePlayPause()
                        }
                        .frame(width: 28)
                        BarButton(systemImage: "forward.fill", help: "Next" + model.shortcuts.hint(.next), size: 17) {
                            player.next()
                        }
                    }
                    .fixedSize()

                    volume(player: player)
                }
                Text(details(of: item))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: item?.id) { track = await model.currentTrack() }
    }

    /// The master volume: mute, slider, and the level as a percentage.
    private func volume(player: PlaybackController) -> some View {
        @Bindable var player = player
        return HStack(spacing: 8) {
            Button { model.toggleMute() } label: {
                Image(systemName: VolumePopoverButton.symbol(for: player.volume))
                    .frame(width: 18)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(player.volume == 0 ? "Unmute" : "Mute")
            Slider(value: $player.volume, in: 0...1)
                .frame(width: 150)
                .accessibilityLabel("Volume")
            Text("\(Int((player.volume * 100).rounded()))%")
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
    }

    /// "128 BPM · 8A · House · 4/4 · phrase 16 bars", with only the parts that are known.
    private func details(of item: PlayableItem?) -> String {
        guard let item else { return "Nothing is playing." }
        var parts: [String] = []
        if let bpm = item.bpm, bpm > 0 {
            parts.append("\(dashboardTempoText(bpm)) BPM")
        } else {
            parts.append("Tempo not measured yet")
        }
        if let key = item.musicalKey { parts.append(key.camelot) }
        if let genre = track?.genre, !genre.isEmpty, track?.id == item.id { parts.append(genre) }
        if let beats = item.beatsPerBar { parts.append(beats == 4 ? "4/4" : "\(beats) beats per bar") }
        if let bars = item.barsPerPhrase { parts.append("phrase \(bars) bars") }
        return parts.joined(separator: " · ")
    }
}