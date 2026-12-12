import PlayerCore
import Skins
import SwiftUI

/// Settings, Playback: crossfade, volume normalization (Sound Check) and playback speed.
struct PlaybackSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(ThemeStore.self) private var themes
    @AppStorage(PlaybackPrefs.crossfade) private var crossfade = 0.0
    @AppStorage(PlaybackPrefs.crossfadeSkipsAlbum) private var skipsAlbum = true
    @AppStorage(PlaybackPrefs.beatmatch) private var beatmatch = false
    @AppStorage(PlaybackPrefs.bassSwap) private var bassSwap = true
    @AppStorage(PlaybackPrefs.autoMix) private var autoMix = false
    @AppStorage(PlaybackPrefs.mixLength) private var mixLength = 30.0
    @AppStorage(PlaybackPrefs.tempoAnalysis) private var tempoAnalysis = false
    @AppStorage(PlaybackPrefs.cueAtFirstKick) private var cueAtFirstKick = true
    @AppStorage(PlaybackPrefs.normalization) private var normalization = VolumeNormalization.off
    @AppStorage(PlaybackPrefs.rate) private var rate = 1.0
    @AppStorage(PlaybackPrefs.bitPerfect) private var bitPerfect = false
    @AppStorage(PlaybackPrefs.exclusive) private var exclusive = false
    @AppStorage(PlaybackPrefs.readAhead) private var readAhead = false
    @AppStorage(NowPlayingSkin.tapeCueStorageKey) private var tapeCue = true
    @State private var confirmingReanalysis = false

    var body: some View {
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
                Toggle("Bit-perfect playback", isOn: $bitPerfect)
                if bitPerfect {
                    Toggle("Exclusive access to the output device", isOn: $exclusive)
                    OutputStatusRow()
                }
            } header: {
                Text("Bit-Perfect")
            } footer: {
                Text(bitPerfect
                     ? "The output device switches to each song's sample rate and the samples reach it untouched: the equalizer, crossfade, Sound Check and speed are paused, and the volume slider sets the device's own volume. Exclusive access keeps other apps' sounds from mixing in or changing the rate."
                     : "Plays songs exactly as they are in the files: the output device follows each song's sample rate and nothing in Groovelight changes the sound. Best with a USB DAC.")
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

            Group {
            Section {
                Toggle("Crossfade songs", isOn: Binding(get: { crossfade > 0 }, set: { crossfade = $0 ? 6 : 0 }))
                Toggle("Auto-mix every song", isOn: $autoMix)
                if crossfade > 0 || autoMix {
                    LabeledContent(autoMix ? "Mix length" : "Fade length") {
                        HStack {
                            if autoMix {
                                Slider(value: $mixLength, in: 4...60, step: 1)
                                    .frame(width: 220)
                                Text("\(Int(mixLength)) s")
                                    .monospacedDigit()
                                    .frame(width: 34, alignment: .trailing)
                            } else {
                                Slider(value: $crossfade, in: 1...12, step: 1)
                                    .frame(width: 220)
                                Text("\(Int(crossfade)) s")
                                    .monospacedDigit()
                                    .frame(width: 34, alignment: .trailing)
                            }
                        }
                    }
                    Toggle("Keep albums gapless", isOn: $skipsAlbum)
                    Toggle("Detect BPM in the background", isOn: $tempoAnalysis)
                    Toggle("Start songs at the first kick", isOn: $cueAtFirstKick)
                        .help("A song starts on its first kick instead of in the intro before it, and a mix brings the next song in on its first kick too.")
                    Toggle("Beatmatch the crossfade", isOn: $beatmatch)
                        .disabled(autoMix)
                    if beatmatch {
                        Toggle("Swap bass during the fade", isOn: $bassSwap)
                            .disabled(autoMix)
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
                        .help("Songs whose tempo, beat grid and key have been measured. Unreadable songs could not be opened: they are tried again in a week.")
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
                                Text("Songs with a BPM tag are measured again so fades can start on a beat and match keys. A large library can take hours of background work.")
                            }
                    }
                }
            } header: {
                Text("Crossfade")
            } footer: {
                Text(crossfade > 0 || autoMix
                     ? (autoMix ? "Auto-mix overlaps every song by the mix length, beatmatched and with a bass swap. Use Mix to Next Now to start an overlap immediately. " : "Each song fades into the next over the last seconds. ")
                        + (crossfade > 0 ? "With \"Keep albums gapless\", songs that follow each other on the same album play without a fade, as live albums and mixes are meant to be heard. " : "")
                        + (beatmatch || autoMix ? " Beatmatch pitches the next song to the current one's tempo during the fade. With Detect BPM & Key, the fade starts on the outgoing song's phrase boundary and the incoming song enters on its first downbeat. The bass swap hands the low end over mid-fade. Mix This Next finds songs with a matching tempo and Camelot key." : "")
                     : "Songs follow each other gaplessly.")
                    .foregroundStyle(.secondary)
            }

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
        .onChange(of: crossfade) { model.player.crossfadeDuration = crossfade }
        .onChange(of: skipsAlbum) { model.player.crossfadeSkipsSameAlbum = skipsAlbum }
        .onChange(of: beatmatch) { model.player.beatmatchEnabled = beatmatch }
        .onChange(of: bassSwap) { model.player.bassSwapEnabled = bassSwap }
        .onChange(of: autoMix) { _, _ in PlaybackPrefs.apply(to: model.player) }
        .onChange(of: mixLength) { _, _ in PlaybackPrefs.apply(to: model.player) }
        .onChange(of: tempoAnalysis) { model.tempo.setEnabled(tempoAnalysis) }
        .onChange(of: cueAtFirstKick) { model.player.cueAtFirstKick = cueAtFirstKick }
        .onChange(of: normalization) {
            model.player.normalization = normalization
            model.loudness.setEnabled(normalization != .off)
        }
        .onChange(of: rate) { model.player.rate = Float(rate) }
        .onChange(of: bitPerfect) { model.player.bitPerfect = bitPerfect }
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
                Text(output.isBitPerfect ? "Bit-perfect: the song reaches the device untouched." : output.notes.joined(separator: " "))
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
