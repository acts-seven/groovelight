import BeatKit
import LibraryKit
import SwiftUI

/// "Mix this next": songs that fit the current song's tempo (octaves included) and Camelot key.
/// Kept in a sheet so the player itself stays uncluttered.
struct MixSuggestionsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var current: Track?
    @State private var suggestions: [Track] = []
    @State private var isLoading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mix This Next").font(.title2.weight(.bold))
                    if let current {
                        let key = current.keyTonic.map { MusicalKey(tonic: $0, isMinor: current.keyMinor ?? false) }
                        Text("Based on \(current.displayArtist) — \(current.title)"
                             + (current.bpm.map { String(format: " · %d BPM", $0) } ?? "")
                             + (key.map { " · \($0.display) \($0.camelot)" } ?? ""))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
            }

            if isLoading {
                ProgressView("Finding songs that fit…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if suggestions.isEmpty {
                ContentUnavailableView {
                    Label("No Mix Candidates", systemImage: "arrow.triangle.merge")
                } description: {
                    Text(current?.bpm == nil
                         ? "The current song needs a BPM before songs can be matched to it. Use Detect BPM in the song's menu."
                         : "No other measured song is close enough in tempo to mix without stretching it too far.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(suggestions) { track in
                            MixSuggestionRow(track: track, reference: current) {
                                model.playNext([track])
                                dismiss()
                            }
                            Divider().padding(.leading, 72)
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(minWidth: 540, idealWidth: 660, minHeight: 420, idealHeight: 560)
        .task(id: model.player.current?.id) { await load() }
    }

    private func load() async {
        isLoading = true
        guard let id = model.player.current?.id else {
            current = nil
            suggestions = []
            isLoading = false
            return
        }
        let result = try? await model.database.writer.read { db -> (Track?, [Track]) in
            let current = try Track.fetchOne(db, key: id)
            return (current, try current.flatMap { track in try LibraryDatabase.mixSuggestions(db, for: track, limit: 30) } ?? [])
        }
        current = result?.0
        suggestions = result?.1 ?? []
        isLoading = false
    }
}

private struct MixSuggestionRow: View {
    var track: Track
    /// The song being mixed out of: its tempo and key judge the match.
    var reference: Track?
    var playNext: () -> Void
    @State private var isHovering = false

    /// "−1.6%", the pitch the candidate needs to match the current song's tempo (octave aside).
    private var tempoDelta: String? {
        guard let target = reference?.bpm, target > 0, let bpm = track.bpm else { return nil }
        let adjusted = MixPlanner.octaveAdjusted(Double(bpm), nearest: Double(target))
        let percent = (adjusted / Double(target) - 1) * 100
        return String(format: "%+.1f%%", percent)
    }

    /// How the keys relate on the Camelot wheel.
    private var keyRelation: String? {
        guard let tonic = reference?.keyTonic, let candidate = track.keyTonic else { return nil }
        let target = MusicalKey(tonic: tonic, isMinor: reference?.keyMinor ?? false)
        let key = MusicalKey(tonic: candidate, isMinor: track.keyMinor ?? false)
        return switch target.distance(to: key) {
        case 0: "same key"
        case 1: "adjacent key"
        case 2: "fifth apart"
        default: "clashing key"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            ArtworkImage(hash: track.artworkHash, size: .small, cornerRadius: 5)
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).lineLimit(1)
                Text(track.displayArtist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let bpm = track.bpm {
                Text("\(bpm) BPM" + (tempoDelta.map { " (\($0))" } ?? ""))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if let tonic = track.keyTonic {
                let key = MusicalKey(tonic: tonic, isMinor: track.keyMinor ?? false)
                Text(key.camelot)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color.brand)
                    .help("\(key.display), Camelot \(key.camelot)" + (keyRelation.map { " · \($0)" } ?? ""))
            }
            Button("Play Next", action: playNext)
                .buttonStyle(.borderless)
                .opacity(isHovering ? 1 : 0.5)
        }
        .padding(.vertical, 8)
        .contentShape(.rect)
        .onHover { isHovering = $0 }
    }
}
