import PlayerCore
import Skins
import SwiftUI

/// Audio output, Auto Mix, analysis and playback preferences.
struct PlaybackSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(ThemeStore.self) private var themes
    @AppStorage(PlaybackPrefs.tempoAnalysis) private var tempoAnalysis = false
    @AppStorage(PlaybackPrefs.cueAtFirstKick) private var cueAtFirstKick = true
    @AppStorage(PlaybackPrefs.normalization) private var normalization = VolumeNormalization.off
    @AppStorage(PlaybackPrefs.rate) private var rate = 1.0
    @AppStorage(PlaybackPrefs.transitionBars) private var transitionBars = 8
    @AppStorage(PlaybackPrefs.exclusive) private var exclusive = false
    @AppStorage(PlaybackPrefs.readAhead) private var readAhead = false
    @AppStorage(NowPlayingSkin.tapeCueStorageKey) private var tapeCue = true
    @State private var confirmingReanalysis = false

    var body: some View {
        let bitPerfect = model.player.bitPerfect
        Form {
            Section {
                Picker("Theme", selection: Binding(get: { themes.current.id }, set: { id in
                    if let theme = Theme.builtIns.first(where: { $0.id == id }) { themes.select(theme) }
                })) {
                    ForEach(Theme.builtIns) { theme in
                        HStack(spacing: 8) {
                            Circle()
                                .fill(theme.brand)
                                .frame(width: 12, height: 12)
                            Text(theme.name)
                        }
                        .tag(theme.id)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            } header: {
                Text("Appearance")
            } footer: {
                Text("The color of highlights, the player and the waveforms.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Output device", selection: Binding(
                    get: { model.outputSelectionIdentity },
                    set: { model.selectOutputDevice(identity: $0.isEmpty ? nil : $0) }
                )) {
                    Text("System Default").tag("")
                    ForEach(model.availableOutputDevices, id: \.id) { device in
                        Text(model.outputDeviceLabel(device)).tag(device.identity)
                    }
                }
                .pickerStyle(.menu)
                .disabled(bitPerfect)
                if bitPerfect {
                    Text("Turn off bit-perfect to change output.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("Refresh Outputs") { model.refreshOutputDevices() }
                    .controlSize(.small)
                OutputStatusRow()
            } header: {
                Text("Output")
            } footer: {
                Text("Choose where nu-music plays. Model 12 is preferred on this Mac; if it is unavailable, playback follows System Default until you choose another device. This does not change the macOS system output.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Bit-perfect playback", isOn: Binding(
                    get: { model.player.bitPerfect },
                    set: model.setBitPerfect
                ))
                if bitPerfect {
                    Toggle("Exclusive access to the output device", isOn: $exclusive)
                }
            } header: {
                Text("Bit-Perfect")
            } footer: {
                Text(bitPerfect
                     ? "The output device follows each song’s native sample rate. Auto Mix, the equalizer, Sound Check and speed controls are off. Volume uses the device control when available, otherwise a digital fallback."
                     : "Play at each song’s original sample rate. Turning this on switches off Auto Mix.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Read the next song into memory", isOn: $readAhead)
            } header: {
                Text("Memory Buffer")
            } footer: {
                Text("While a song plays, the next one is read whole into memory and plays from there, so a busy or slow drive (an external disk during a backup, a network share) cannot interrupt it. Uses memory for two songs at a time; songs over 400 MB still play from the drive.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Auto Mix", isOn: Binding(
                    get: { model.player.isAutomixing },
                    set: model.setAutoMix
                ))
                Picker("Next transition length", selection: $transitionBars) {
                    ForEach(PlaybackController.supportedTransitionBars, id: \.self) { bars in
                        Text("\(bars) bars · ~\(bars * 2) s").tag(bars)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Next transition length")
                .accessibilityValue("\(transitionBars) bars, approximately \(transitionBars * 2) seconds at 120 BPM")
                .help("The one-shot Next mix length when Auto Mix is off. Seconds are approximate at 120 BPM.")
            } header: {
                Text("Up Next")
            } footer: {
                Text("Next transition length controls a one-shot Next mix when Auto Mix is off. Auto Mix keeps its own phrase-aligned natural handoff and four-bar early Next behavior; Mix This Next turns on Auto Mix. A Next mix turns bit-perfect off and leaves it off.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Start songs at the first kick", isOn: $cueAtFirstKick)
                    .help("When you play a song directly, start at its first detected kick. Auto Mix chooses its own entry point.")
                Toggle("Detect BPM in the background", isOn: $tempoAnalysis)
                if tempoAnalysis {
                    let tempo = model.tempo
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("Analysis")
                            Spacer()
                            if tempo?.isRunning == true, (tempo?.measured ?? 0) < (tempo?.total ?? 0) {
                                ProgressView().controlSize(.small)
                            }
                            Text("\(tempo?.measured ?? 0) of \(tempo?.total ?? 0) measured"
                                 + ((tempo?.failed ?? 0) > 0 ? " · \(tempo?.failed ?? 0) unreadable" : ""))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: Double(tempo?.measured ?? 0), total: Double(max(tempo?.total ?? 1, 1)))
                            .controlSize(.small)
                            .accessibilityLabel("Analysis progress")
                            .accessibilityValue("\(tempo?.measured ?? 0) of \(tempo?.total ?? 0) songs measured")
                    }
                    .help("Progress includes tempo, beat grid and key analysis. Unreadable songs are retried after a week.")
                    HStack(spacing: 10) {
                        let paused = tempo?.isPaused == true
                        Button(paused ? "Resume Analysis" : "Pause Analysis") {
                            if paused { tempo?.resume() } else { tempo?.pause() }
                        }
                        .disabled(tempo == nil || (!paused && tempo?.isRunning != true))
                        if let failures = tempo?.failedTracks, !failures.isEmpty {
                            DisclosureGroup("\(failures.count) songs could not be read") {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(failures.prefix(30)) { track in
                                        Text(track.title).font(.caption)
                                        Text(track.reason).font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    Button("Re-measure Library for Beatmatching") { confirmingReanalysis = true }
                        .help("Measures beat phase and key for songs that already have a BPM tag. Runs in the background, pausing while music plays.")
                        .alert("Re-measure Library?", isPresented: $confirmingReanalysis) {
                            Button("Re-measure", role: .destructive) { model.reanalyzeForBeatmatch() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This measures tempo, beat grids and keys again, including songs with BPM tags. A large library can take hours.")
                        }
                }
            } header: {
                Text("Beat Analysis")
            }

            Group {
                Section {
                    Picker("Volume normalization", selection: $normalization) {
                        Text("Off").tag(VolumeNormalization.off)
                        Text("Songs").tag(VolumeNormalization.track)
                        Text("Albums").tag(VolumeNormalization.album)
                    }
                    .pickerStyle(.segmented)
                    if normalization != .off {
                        let loudness = model.loudness
                        LabeledContent("Songs without ReplayGain") {
                            HStack(spacing: 8) {
                                if loudness?.isRunning == true, (loudness?.measured ?? 0) < (loudness?.total ?? 0) {
                                    ProgressView().controlSize(.small)
                                }
                                Text("\(loudness?.measured ?? 0) of \(loudness?.total ?? 0) measured")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Sound Check")
                } footer: {
                    Text("Plays songs at the same perceived loudness, like Sound Check, from their ReplayGain tags. Songs without tags are measured in the background (EBU R128). \"Albums\" keeps the differences between the songs of an album.")
                        .foregroundStyle(.secondary)
                }

                Section {
                    LabeledContent("Playback speed") {
                        Picker("Playback speed", selection: $rate) {
                            ForEach(PlaybackPrefs.speeds, id: \.self) { speed in
                                Text(PlaybackPrefs.speedLabel(speed)).tag(Double(speed))
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                } header: {
                    Text("Speed")
                } footer: {
                    Text("Changes the speed without changing the pitch. Also in Controls, Playback Speed.")
                        .foregroundStyle(.secondary)
                }
            }
            // Bypassed while bit-perfect playback is on.
            .disabled(bitPerfect)
            Section {
                Toggle("Tape sound when cueing", isOn: $tapeCue)
            } header: {
                Text("Cassette Deck")
            } footer: {
                Text("In Now Playing's cassette deck, holding Rewind or Fast Forward plays the tape racing past the heads, as a real deck does.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshOutputDevices() }
        .onChange(of: tempoAnalysis) { model.tempo.setEnabled(tempoAnalysis) }
        .onChange(of: cueAtFirstKick) { model.player.cueAtFirstKick = cueAtFirstKick }
        .onChange(of: normalization) {
            model.player.normalization = normalization
            model.loudness.setEnabled(normalization != .off)
        }
        .onChange(of: rate) { model.player.rate = Float(rate) }
        .onChange(of: transitionBars) { model.player.nextTransitionBars = transitionBars }
        .onChange(of: exclusive) { model.player.exclusiveAccess = exclusive }
        .onChange(of: readAhead) { ReadAhead.shared.isEnabled = readAhead }
    }
}

/// The output device and whether the current song reaches it bit-perfect.
struct OutputStatusRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let output = model.player.output
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: output.isBitPerfect ? "checkmark.seal.fill" : "hifispeaker")
                    .foregroundStyle(output.isBitPerfect ? Color.green : .secondary)
                Text(output.deviceName ?? "Output device")
                Spacer()
                Text(OutputStatusRow.format(rate: output.deviceRate, bits: output.deviceBitDepth))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if model.player.current != nil {
                Text(output.isBitPerfect ? "Bit-perfect: native sample rate. Volume uses the device control when available, otherwise a digital fallback." : output.notes.joined(separator: " "))
                    .font(.caption)
                    .foregroundStyle(output.isBitPerfect ? Color.green : .orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static func format(rate: Double, bits: Int?) -> String {
        guard rate > 0 else { return "" }
        let khz = (rate / 1_000).formatted(.number.precision(.fractionLength(0...1)))
        return bits.map { "\(khz) kHz, \($0)-bit" } ?? "\(khz) kHz"
    }
}
