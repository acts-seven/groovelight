import BeatKit
import LibraryKit
import PlayerCore
import SwiftUI

/// A titled card of the dashboard.
struct DashboardCard<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).dashboardCardTitle()
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 16))
    }
}

/// AUTO MIX: the switch, how long a mix is, the bass swap, and the button that starts one now.
struct DashboardAutoMixCard: View {
    /// How many bars a mix should span. The engine reads this key when it plans phrase-long mixes.
    static let phraseBarsKey = "player.mixPhraseBars"

    @Environment(AppModel.self) private var model
    @AppStorage(DashboardAutoMixCard.phraseBarsKey) private var phraseBars = 16

    var body: some View {
        let player = model.player
        DashboardCard(title: "Auto Mix") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Mix each song into the next", isOn: Binding(get: { player.isAutomixing }, set: setAutoMix))
                    .toggleStyle(.switch)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Phrase")
                        Spacer()
                        Picker("Phrase", selection: $phraseBars) {
                            Text("16 bars").tag(16)
                            Text("32 bars").tag(32)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    Text(lengthCaption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("Swap the bass mid-mix", isOn: Binding(get: { player.bassSwapEnabled }, set: setBassSwap))
                    .toggleStyle(.switch)

                Button("Mix to Next Now") { player.mixNextNow() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canMixNow(player))
                    .help("Starts the mix into the next song right away, instead of waiting for this one to end.")
            }
        }
    }

    /// How long the chosen phrase is on the song that is playing.
    private var lengthCaption: String {
        guard let grid = MixForecast.grid(of: model.player.current) else {
            return "A mix will span \(phraseBars) bars."
        }
        let bars = MixPlanner.phraseBars(for: grid, preferred: phraseBars)
        let seconds = Int((Double(bars) * grid.secondsPerBar).rounded())
        return "A mix will span \(bars) bars: about \(seconds) seconds on this song."
    }

    private func canMixNow(_ player: PlaybackController) -> Bool {
        player.state == .playing && !player.isMixing && !player.bitPerfect && player.current != nil
            && player.queue.nextForAutoAdvance != nil
    }

    /// The same switch as in Settings, Playback: it also applies the saved mix settings (length, beatmatch).
    private func setAutoMix(_ on: Bool) {
        let player = model.player
        player.isAutomixing = on
        UserDefaults.standard.set(on, forKey: PlaybackPrefs.autoMix)
        PlaybackPrefs.apply(to: player)
        // Auto Mix turns the bass swap on by itself; the switch on this card has the last word.
        player.bassSwapEnabled = UserDefaults.standard.bool(forKey: PlaybackPrefs.bassSwap)
    }

    private func setBassSwap(_ on: Bool) {
        model.player.bassSwapEnabled = on
        UserDefaults.standard.set(on, forKey: PlaybackPrefs.bassSwap)
    }
}

/// MIX QUEUE: the songs that play next, each with Play Now and Remove.
struct DashboardMixQueueCard: View {
    @Environment(AppModel.self) private var model
    /// Genres of the queued songs (the queue itself only knows tempo and key).
    @State private var genres: [Int64: String] = [:]

    var body: some View {
        let player = model.player
        let queue = player.queue
        let first = (queue.currentIndex ?? -1) + 1
        let upcoming = Array(queue.upcoming)
        let ids = upcoming.map(\.id)
        DashboardCard(title: "Mix Queue") {
            if upcoming.isEmpty {
                Text("Nothing is queued next. Play an album, or use Play Next on a song.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(upcoming.enumerated()), id: \.element.id) { offset, item in
                            DashboardQueueRow(number: offset + 1, item: item, genre: genres[item.id],
                                              reason: Self.reason(for: item),
                                              playNow: { player.jump(toQueueIndex: first + offset) },
                                              remove: { player.removeFromQueue(at: first + offset) })
                            if offset < upcoming.count - 1 { Divider() }
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
        }
        .observing(model.database, id: ids, { db in ids.isEmpty ? [] : try Track.fetchAll(db, keys: ids) }) { tracks in
            genres = Dictionary(uniqueKeysWithValues: tracks.compactMap { track in
                track.id.flatMap { id in track.genre.map { (id, $0) } }
            })
        }
    }

    /// Why the auto-picker chose this song, in one line ("same key, 2% faster").
    /// The picker (BeatKit.AutoMixPicker) is being built in parallel and does not explain its picks yet: this is the
    /// one place to fill in when it can. An empty reason leaves the line out of the row.
    private static func reason(for item: PlayableItem) -> String? { nil }
}

private struct DashboardQueueRow: View {
    var number: Int
    var item: PlayableItem
    var genre: String?
    var reason: String?
    var playNow: () -> Void
    var remove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("\(number)")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 20, alignment: .trailing)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(details)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let reason, !reason.isEmpty {
                    Text(reason)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Button("Play Now", action: playNow)
                .buttonStyle(.borderless)
                .controlSize(.small)
            Button("Remove", action: remove)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 5)
    }

    /// What the queue knows about the song: artist, and whatever was measured (tempo, key) or read from its tags (genre).
    private var details: String {
        var parts = [item.artist]
        if let bpm = item.bpm, bpm > 0 { parts.append("\(Int(bpm.rounded())) BPM") }
        if let key = item.musicalKey { parts.append(key.camelot) }
        if let genre, !genre.isEmpty { parts.append(genre) }
        return parts.joined(separator: " · ")
    }
}