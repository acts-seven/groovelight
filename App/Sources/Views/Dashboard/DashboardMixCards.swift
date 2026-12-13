import BeatKit
import GRDB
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

/// Auto Mix chooses the transition for each pair of songs.
struct DashboardAutoMixCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        DashboardCard(title: "Auto Mix") {
            Toggle("Mix songs automatically", isOn: Binding(get: { player.isAutomixing }, set: { model.setAutoMix($0) }))
                .toggleStyle(.switch)
            Text("Auto Mix blends songs in queue order and matches the beat when the tracks fit.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Next") { player.next() }
                .buttonStyle(.borderedProminent)
                .disabled(!player.canMixNow)
                .help("Blend into the next song without waiting for this one to end.")
        }
    }
}

/// MIX QUEUE: the songs that play next, each with Play Now and Remove.
struct DashboardMixQueueCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        let upcoming = player.queue.upcoming
        DashboardCard(title: "Mix Queue") {
            if upcoming.isEmpty {
                Text("Nothing is queued next. Play an album, or use Play Next on a song.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        // Slice indices are queue positions, including when a track appears twice.
                        ForEach(upcoming.indices, id: \.self) { index in
                            let item = upcoming[index]
                            VStack(spacing: 0) {
                                DashboardQueueRow(number: index - upcoming.startIndex + 1, item: item,
                                                  reason: model.autoMixReasons[item.id],
                                                  playNow: { model.playQueueIndex(index) },
                                                  remove: { player.removeFromQueue(at: index) })
                                if index + 1 < upcoming.endIndex { Divider() }
                            }
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
        }
    }
}

private struct DashboardQueueRow: View {
    @Environment(AppModel.self) private var model
    @State private var tag: (id: Int64, genre: String?)?
    var number: Int
    var item: PlayableItem
    var reason: String?
    var playNow: () -> Void
    var remove: () -> Void

    var body: some View {
        let id = item.id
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
        // Only visible rows need a genre. A reorder can replace the song at this position.
        .observing(model.database, id: id, { db in
            try String.fetchOne(db, sql: "SELECT genre FROM track WHERE id = ?", arguments: [id])
        }) { genre in
            guard !Task.isCancelled else { return }
            tag = (id, genre)
        }
    }

    /// What the queue knows about the song: artist, and whatever was measured (tempo, key) or read from its tags (genre).
    private var details: String {
        var parts = [item.artist]
        if let bpm = item.bpm, bpm > 0 { parts.append("\(dashboardTempoText(bpm)) BPM") }
        if let key = item.musicalKey { parts.append(key.camelot) }
        if let tag, tag.id == item.id, let genre = tag.genre, !genre.isEmpty { parts.append(genre) }
        return parts.joined(separator: " · ")
    }
}
