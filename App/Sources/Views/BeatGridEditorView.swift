import BeatKit
import LibraryKit
import SwiftUI

/// A small grid editor for one song: tap tempo, nudge the first beat, or halve/double the tempo.
/// It stays in a sheet so the normal player UI is not crowded with DJ controls.
struct BeatGridEditorView: View {
    var track: Track
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var tempoText: String
    @State private var saveError: String?
    private var bpm: Double? {
        let original = track.bpmExact ?? Double(track.bpm ?? 120)
        if tempoText == Self.formattedBPM(original), (20...300).contains(original) { return original }
        guard let value = try? Double(tempoText, format: .number, lenient: false),
              value.isFinite, (20...300).contains(value) else { return nil }
        return value
    }
    private func setBPM(_ value: Double) {
        tempoText = Self.formattedBPM(min(300, max(20, value)))
    }
    private static func formattedBPM(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...4)))
    }
    @State private var phase: Double
    @State private var taps: [Date] = []
    @State private var message = "Tap along with the beat (at least three taps)."

    init(track: Track) {
        self.track = track
        _tempoText = State(initialValue: Self.formattedBPM(track.bpmExact ?? Double(track.bpm ?? 120)))
        _phase = State(initialValue: track.beatPhase ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Beat Grid").font(.title2.weight(.bold))
                    Text(track.title).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
            }

            TrackWaveformView(track: track, grid: bpm.map {
                BeatGrid(bpm: $0, firstBeat: phase, beatsPerBar: track.beatsPerBar ?? 4)
            })

            GroupBox("Tempo") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        TextField("BPM", text: $tempoText)
                            .textFieldStyle(.roundedBorder).monospacedDigit().frame(width: 120)
                        Text("BPM").foregroundStyle(.secondary)
                        Group {
                            Button("−1") { if let bpm { setBPM(bpm - 1) } }
                            Button("+1") { if let bpm { setBPM(bpm + 1) } }
                            Button("½") { if let bpm { setBPM(bpm / 2) } }
                            Button("×2") { if let bpm { setBPM(bpm * 2) } }
                        }.disabled(bpm == nil)
                    }
                    Button {
                        tap()
                    } label: {
                        Text("Tap Tempo").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    Text(bpm == nil ? "Enter a tempo from 20 to 300 BPM." : message).font(.caption).foregroundStyle(.secondary)
                }
                .padding(8)
            }

            GroupBox("Bar 1 downbeat") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(format: "%.3f s", phase)).font(.title3.monospacedDigit())
                    HStack(spacing: 8) {
                        Button("−0.01 s") { phase = max(0, phase - 0.01) }
                        Button("+0.01 s") { phase = min(track.duration, phase + 0.01) }
                        Button("−1 beat") { if let bpm { phase = max(0, phase - 60 / bpm) } }
                        Button("+1 beat") { if let bpm { phase = min(track.duration, phase + 60 / bpm) } }
                    }
                    Text("Move the anchor until the grid's beats sit on the song's kicks. Whole beats change where phrases begin; 0.01 s moves the beat itself.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(8)
            }

            if let saveError { Text(saveError).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("Re-detect") {
                    model.detectBPM(for: track)
                    dismiss()
                }
                .disabled(track.gridLocked == true)
                .help(track.gridLocked == true ? "Your saved grid is protected from analysis." : "Analyze this track again.")
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    guard let bpm else { return }
                    do {
                        try model.saveGrid(for: track, bpm: bpm, phase: phase)
                        dismiss()
                    } catch { saveError = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent)
                .disabled(bpm == nil)
            }
        }
        .padding(20)
        .frame(width: 540)
    }

    private func tap() {
        let now = Date.now
        if let previous = taps.last, now.timeIntervalSince(previous) > 3 { taps.removeAll() }
        taps.append(now)
        if taps.count > 5 { taps.removeFirst() }
        guard taps.count >= 3 else {
            message = "Keep tapping with the beat…"
            return
        }
        let intervals = zip(taps, taps.dropFirst()).map { $1.timeIntervalSince($0) }
        let average = intervals.reduce(0, +) / Double(intervals.count)
        guard (0.2...3).contains(average) else {
            message = "Taps too far apart — try again."
            return
        }
        setBPM((6000 / average).rounded() / 100)
        message = "\(taps.count) taps · \(tempoText) BPM"
    }
}
