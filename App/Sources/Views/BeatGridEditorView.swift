import LibraryKit
import SwiftUI

/// A small grid editor for one song: tap tempo, nudge the first beat, or halve/double the tempo.
/// It stays in a sheet so the normal player UI is not crowded with DJ controls.
struct BeatGridEditorView: View {
    var track: Track
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var bpm: Double
    @State private var phase: Double
    @State private var taps: [Date] = []
    @State private var message = "Tap along with the beat (at least three taps)."

    init(track: Track) {
        self.track = track
        _bpm = State(initialValue: Double(track.bpm ?? 120))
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
                Button("Done") { dismiss() }
            }

            GroupBox("Tempo") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("\(bpm, format: .number.precision(.fractionLength(1))) BPM")
                            .font(.title3.weight(.semibold).monospacedDigit())
                            .frame(width: 130, alignment: .leading)
                        Button("−1") { bpm = max(20, bpm - 1) }
                        Button("+1") { bpm = min(300, bpm + 1) }
                        Button("½") { bpm = max(20, bpm / 2) }
                        Button("×2") { bpm = min(300, bpm * 2) }
                    }
                    Button {
                        tap()
                    } label: {
                        Text("Tap Tempo").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                .padding(8)
            }

            GroupBox("First beat (phase)") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(format: "%.3f s", phase)).font(.title3.monospacedDigit())
                    HStack(spacing: 8) {
                        Button("−0.01 s") { phase = max(0, phase - 0.01) }
                        Button("+0.01 s") { phase += 0.01 }
                        Button("−1 beat") { phase = max(0, phase - 60 / max(bpm, 1)) }
                        Button("+1 beat") { phase += 60 / max(bpm, 1) }
                    }
                    Text("Move the anchor until the grid's beats sit on the song's kicks. Whole beats change where phrases begin; 0.01 s moves the beat itself.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(8)
            }

            HStack {
                Button("Re-detect") {
                    model.detectBPM(for: track)
                    dismiss()
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    model.saveGrid(for: track, bpm: bpm, phase: phase)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 470)
    }

    private func tap() {
        let now = Date.now
        taps.append(now)
        if taps.count > 5 { taps.removeFirst() }
        guard taps.count >= 3 else {
            message = "Keep tapping with the beat…"
            return
        }
        let intervals = zip(taps, taps.dropFirst()).map { $1.timeIntervalSince($0) }
        let average = intervals.reduce(0, +) / Double(intervals.count)
        guard average > 0.15, average < 2 else {
            message = "Taps too far apart — try again."
            return
        }
        bpm = (60 / average).rounded()
        message = "\(taps.count) taps · \(Int(bpm)) BPM"
    }
}
