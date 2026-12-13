import LibraryKit
import PlayerCore
import SwiftUI

/// Keep seeking available while the decoder reads the track or if the file is unavailable.
struct ScrubBar: View {
    var item: PlayableItem?
    var value: Double
    var duration: Double
    var isActive: Bool
    var onChange: (Double, Bool) -> Void
    @Environment(AppModel.self) private var model
    @State private var loaded: (source: WaveformSource, wave: SourceWaveform)?

    var body: some View {
        let source = item.map(WaveformSource.init)
        let wave = source == loaded?.source ? loaded?.wave : nil
        let length = wave?.duration ?? (duration > 0 ? duration : 1)
        let time = min(length, max(0, value))
        GeometryReader { geometry in
            Group {
                if let wave {
                    TrackWaveformCanvas(wave: wave, range: 0..<length, grid: nil, cue: nil, lastKick: nil,
                                        selection: nil, playhead: time, shadePlayed: true)
                        .opacity(isActive ? 1 : 0.9)
                } else {
                    ZStack(alignment: .leading) {
                        Capsule().fill(.primary.opacity(0.15))
                        Capsule().fill(.primary.opacity(0.7))
                            .frame(width: geometry.size.width * time / length)
                    }
                    .frame(height: isActive ? 5 : 3)
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                onChange(min(max(drag.location.x / max(1, geometry.size.width), 0), 1) * length, false)
            }.onEnded { drag in
                onChange(min(max(drag.location.x / max(1, geometry.size.width), 0), 1) * length, true)
            })
            .animation(.snappy(duration: 0.15), value: isActive)
        }
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(formatDuration(time)) of \(formatDuration(length))")
        .accessibilityAdjustableAction { direction in
            onChange(min(length, max(0, time + (direction == .increment ? 5 : -5))), true)
        }
        .task(id: source, priority: .utility) {
            loaded = nil
            guard let source, let wave = try? await source.loadOverview(in: model.database),
                  !Task.isCancelled else { return }
            loaded = (source, wave)
        }
    }
}

struct VolumeControl: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var player = model.player
        HStack(spacing: 6) {
            Button {
                model.toggleMute()
            } label: {
                Image(systemName: player.volume == 0 ? "speaker.slash.fill" : "speaker.wave.1.fill")
                    .frame(width: 16)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(player.volume == 0 ? "Unmute" : "Mute")
            Slider(value: $player.volume, in: 0...1)
                .controlSize(.mini)
                .frame(width: 80)
        }
    }
}

/// Speaker button that opens a volume slider in a popover; used when the bar is too narrow for an inline slider.
struct VolumePopoverButton: View {
    @Environment(AppModel.self) private var model
    @State private var isShowingSlider = false

    var body: some View {
        @Bindable var player = model.player
        BarButton(systemImage: Self.symbol(for: player.volume), help: "Volume", isOn: isShowingSlider) {
            isShowingSlider.toggle()
        }
        .popover(isPresented: $isShowingSlider, arrowEdge: .top) {
            HStack(spacing: 10) {
                Button {
                    player.volume = player.volume == 0 ? 0.8 : 0
                } label: {
                    Image(systemName: Self.symbol(for: player.volume))
                        .frame(width: 18)
                }
                .buttonStyle(.plain)
                .help(player.volume == 0 ? "Unmute" : "Mute")
                Slider(value: $player.volume, in: 0...1)
                    .frame(width: 160)
                Text("\(Int((player.volume * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
            }
            .padding(12)
        }
    }

    static func symbol(for volume: Float) -> String {
        switch volume {
        case 0: "speaker.slash.fill"
        case ..<0.34: "speaker.wave.1.fill"
        case ..<0.67: "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
    }
}
