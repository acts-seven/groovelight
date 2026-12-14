import PlayerCore
import SwiftUI

/// BEAT TOOLS: correct the beat grid of the song that is playing.
struct DashboardBeatToolsCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        DashboardCard(title: "Beat Tools") {
            VStack(alignment: .leading, spacing: 10) {
                Button("Beat Grid Editor…") {
                    Task { if let track = await model.currentTrack() { model.gridEditorTrack = track } }
                }
                .disabled(model.player.current == nil)
                Button("Re-measure This Song") {
                    Task { if let track = await model.currentTrack() { model.remeasure(track) } }
                }
                .disabled(model.player.current == nil)
                .help("Clears this song's measured tempo, beat grid and key, and measures it again in the background.")
                Text("Fix the tempo or the first beat of the song that's playing, or measure it again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// OUTPUT: where the sound goes, and whether it plays at the file's native sample rate.
struct DashboardOutputCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        let output = player.output
        DashboardCard(title: "Output") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: output.isBitPerfect ? "checkmark.seal.fill" : "hifispeaker")
                        .foregroundStyle(output.isBitPerfect ? Color.green : Color.secondary)
                    Text(output.deviceName ?? "No output device")
                    Text(OutputStatusRow.format(rate: output.deviceRate, bits: output.deviceBitDepth))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Output device") {
                    Menu {
                        Button("System Default") { model.selectOutputDevice(identity: nil) }
                        ForEach(model.availableOutputDevices, id: \.id) { device in
                            Button(model.outputDeviceLabel(device)) { model.selectOutputDevice(identity: device.identity) }
                        }
                    } label: {
                        Label(model.outputSelectionLabel, systemImage: "speaker.wave.2")
                            .font(.caption)
                            .lineLimit(1)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(player.bitPerfect)
                    .help(player.bitPerfect ? "Turn off bit-perfect to change output" : "Choose where nu-music plays")
                    .accessibilityLabel("Output device")
                    .accessibilityValue(model.outputSelectionLabel)
                }
                if player.bitPerfect {
                    Text("Turn off bit-perfect to change output.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 18) {
                    Toggle("Bit-perfect", isOn: Binding(get: { player.bitPerfect }, set: { model.setBitPerfect($0) }))
                        .toggleStyle(.switch)
                        .help("Plays songs at their native sample rate: the output device follows each song's rate. Volume uses the device control when available, otherwise a digital fallback.")
                    Toggle("Exclusive", isOn: Binding(get: { player.exclusiveAccess }, set: setExclusive))
                        .toggleStyle(.switch)
                        .disabled(!player.bitPerfect)
                        .help("Keeps other apps from changing the device's rate or mixing their sound in. Needs bit-perfect playback.")
                }
                if player.current != nil, !output.notes.isEmpty {
                    Text(output.notes.joined(separator: " "))
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if output.isBitPerfect {
                    Text("Bit-perfect: native sample rate. Volume uses the device control when available, otherwise a digital fallback.")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        }
        .onAppear { model.refreshOutputDevices() }
    }

    private func setExclusive(_ on: Bool) {
        model.player.exclusiveAccess = on
        UserDefaults.standard.set(on, forKey: PlaybackPrefs.exclusive)
    }
}

/// LIBRARY: how much of it has been measured, and the windows that have no place on the decks.
struct DashboardLibraryCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let tempo = model.tempo
        let measured = tempo?.measured ?? 0
        let total = tempo?.total ?? 0
        let failed = tempo?.failed ?? 0
        let isMeasuring = tempo?.isRunning == true && measured < total
        DashboardCard(title: "Library") {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("Analysis")
                            .font(.subheadline.weight(.medium))
                        if isMeasuring { ProgressView().controlSize(.small) }
                        Spacer()
                        Text("\(measured.formatted()) / \(total.formatted()) measured"
                             + (failed > 0 ? " · \(failed.formatted()) unreadable" : ""))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: Double(measured), total: Double(max(total, 1)))
                        .controlSize(.small)
                        .accessibilityLabel("Analysis progress")
                        .accessibilityValue("\(measured) of \(total) songs measured")
                }
                .help("Songs whose tempo, beat grid and key have been measured, out of the whole library."
                      + (failed > 0 ? " Unreadable songs could not be opened: they are tried again in a week." : ""))
                HStack(spacing: 10) {
                    Button("Equalizer", systemImage: "slider.vertical.3") { openWindow(id: WindowID.equalizer) }
                    Button("Visualizer", systemImage: "waveform") { openWindow.visualizer() }
                    Button("Cassettes", systemImage: "cassette.tape") { openWindow(id: WindowID.cassettes) }
                    Spacer()
                    Button("Settings…", systemImage: "gearshape") { openSettings() }
                }
            }
        }
    }
}