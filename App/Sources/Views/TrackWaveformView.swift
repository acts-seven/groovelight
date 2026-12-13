import BeatKit
import LibraryKit
import PlayerCore
import SwiftUI

/// Both views use decoded track-relative time. Clicking the overview moves the magnified window.
struct TrackWaveformView: View {
    let track: Track
    let grid: BeatGrid?
    @Environment(AppModel.self) private var model
    @State private var waveform: SourceWaveform?
    @State private var error: String?
    @State private var focus: Double
    @State private var zoom = 4

    init(track: Track, grid: BeatGrid?) {
        self.track = track
        self.grid = grid
        _focus = State(initialValue: track.firstKickAt ?? grid?.firstBeat ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let waveform {
                let duration = waveform.duration
                let player = model.player
                let playing = player.current.map(WaveformSource.init) == WaveformSource(track)
                let playhead = playing ? player.currentTime : nil
                let span = min(Double(zoom), duration)
                let lower = min(max(0, focus - span / 2), duration - span)
                let visible = lower..<(lower + span)
                TrackWaveformCanvas(wave: waveform, range: 0..<duration, grid: nil, cue: track.firstKickAt, lastKick: track.lastKickAt,
                                    selection: visible, playhead: playhead)
                    .frame(height: 38)
                    .overlay {
                        GeometryReader { geometry in
                            Color.clear.contentShape(Rectangle()).gesture(
                                DragGesture(minimumDistance: 0).onChanged { drag in
                                    focus = min(duration, max(0, duration * drag.location.x / max(1, geometry.size.width)))
                                }
                            )
                        }
                    }
                    .accessibilityLabel("Full waveform, inspection position")
                    .accessibilityValue(seconds(focus))
                    .accessibilityAdjustableAction { direction in
                        focus = min(duration, max(0, focus + (direction == .increment ? span : -span)))
                    }
                    .help("Click or drag to inspect part of the track.")
                TrackWaveformCanvas(wave: waveform, range: visible, grid: grid, cue: track.firstKickAt, lastKick: track.lastKickAt,
                                    selection: nil, playhead: playhead, detail: true)
                    .frame(height: 82)
                    .help("The detail view scales quiet passages to reveal attack timing.")
                    .accessibilityLabel("Detailed waveform from \(seconds(lower)) to \(seconds(visible.upperBound))")
                HStack {
                    Text("\(seconds(lower)) – \(seconds(visible.upperBound))")
                        .monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button { focus = max(0, lower + span / 2 - span * 0.8) } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(lower <= 0).accessibilityLabel("Earlier audio")
                    Button { focus = min(duration, lower + span / 2 + span * 0.8) } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(visible.upperBound >= duration).accessibilityLabel("Later audio")
                    Picker("Zoom", selection: $zoom) {
                        ForEach([1, 4, 16], id: \.self) { Text("\($0) s").tag($0) }
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 124)
                }
                HStack {
                    Label("Bass", systemImage: "waveform").foregroundStyle(Color.brand)
                    if grid != nil { Label("Downbeat", systemImage: "line.vertical").foregroundStyle(.secondary) }
                    if let cue = track.firstKickAt {
                        Button { focus = cue } label: {
                            Label("First kick · \(seconds(cue))", systemImage: "flag.fill")
                        }
                        .buttonStyle(.plain).foregroundStyle(.orange)
                    }
                    if let last = track.lastKickAt {
                        Button { focus = last } label: {
                            Label("Last kick · \(seconds(last))", systemImage: "flag.checkered")
                        }
                        .buttonStyle(.plain).foregroundStyle(.pink)
                    }
                }
            } else {
                if let error { Text(error).foregroundStyle(.secondary) }
                else { ProgressView("Reading waveform…").controlSize(.small) }
            }
        }
        .font(.caption)
        .task(id: WaveformSource(track)) {
            waveform = nil
            error = nil
            do {
                let wave = try await WaveformSource(track).load()
                try Task.checkCancellation()
                focus = min(wave.duration, max(0, track.firstKickAt ?? grid?.firstBeat ?? 0))
                waveform = wave
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self.error = "Waveform unavailable. " + error.localizedDescription }
            }
        }
    }

    private func seconds(_ time: Double) -> String { String(format: "%.3f s", time) }
}

/// A metadata refresh or a new beat grid does not change the decoded audio.
struct WaveformSource: Equatable, Sendable {
    let url: URL
    let start: Double?
    let end: Double?

    init(_ item: PlayableItem) {
        url = item.url
        start = item.startTime
        end = item.endTime
    }

    init(_ track: Track) {
        url = track.url
        start = track.startTime
        end = track.endTime
    }

    func load() async throws -> SourceWaveform {
        try await WaveformCache.shared.load(url: url, start: start, end: end)
    }

    /// Compact peaks are suitable for whole-track displays only. Keep them out of the detail cache.
    func cachedOverview(in database: LibraryDatabase) async -> SourceWaveform? {
        guard let libraryURL = database.batchLibraryURL, !Task.isCancelled else { return nil }
        return await Task.detached(priority: .utility) {
            try? BatchAnalysisCache.overview(libraryURL: libraryURL, url: url, start: start, end: end)
        }.value
    }

    func loadOverview(in database: LibraryDatabase) async throws -> SourceWaveform {
        if let overview = await cachedOverview(in: database) { return overview }
        try Task.checkCancellation()
        return try await load()
    }
}

/// Only the markers move at playback speed. Recompute full-song columns on a source,
/// zoom, or backing-size change, never on every tick of the playhead.
struct WaveformTrace: View, Equatable {
    let wave: SourceWaveform
    let range: Range<Double>
    let tint: Color
    let detail: Bool
    @Environment(\.displayScale) private var displayScale

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.wave.id == rhs.wave.id && lhs.range == rhs.range && lhs.tint == rhs.tint && lhs.detail == rhs.detail
    }

    var body: some View {
        Canvas { context, size in
            Self.draw(wave, range: range, tint: tint, detail: detail, width: size.width, height: size.height,
                      displayScale: displayScale, context: &context)
        }
    }

    static func draw(_ wave: SourceWaveform, range: Range<Double>, tint: Color, detail: Bool,
                     width: CGFloat, height: CGFloat, displayScale: CGFloat, context: inout GraphicsContext) {
        let count = Int((width * displayScale).rounded(.up))
        guard count > 0, height > 0 else { return }
        let pixel = width / CGFloat(count)
        let mid = height / 2
        let peaks = wave.columns(in: range, count: count)
        // Preserve signed extrema. Use a fixed square-root scale on every overview to
        // expose quiet fades. Only the magnified inspection window uses local gain.
        let ceiling = detail ? peaks.reduce(Float(0)) { max($0, $1.high, -$1.low, $1.bass) } : 1
        let gain = min(32, 1 / max(0.001, CGFloat(ceiling)))
        func amplitude(_ value: Float) -> CGFloat {
            let magnitude = min(1, abs(CGFloat(value)) * gain)
            return (value < 0 ? -1 : 1) * (detail ? magnitude : magnitude.squareRoot()) * mid * 0.94
        }
        var signal = Path(), bass = Path()
        for (i, peak) in peaks.enumerated() {
            let pos = (CGFloat(i) + 0.5) * pixel
            if peak.high != 0 || peak.low != 0 {
                let top = mid - amplitude(peak.high)
                let bottom = mid - amplitude(peak.low)
                let pad = max(0, pixel - (bottom - top)) / 2
                signal.move(to: CGPoint(x: pos, y: top - pad))
                signal.addLine(to: CGPoint(x: pos, y: bottom + pad))
            }
            if peak.bass > 0 {
                let extent = amplitude(peak.bass)
                bass.move(to: CGPoint(x: pos, y: mid - extent))
                bass.addLine(to: CGPoint(x: pos, y: mid + extent))
            }
        }
        context.stroke(signal, with: .color(.primary.opacity(0.56)), lineWidth: pixel)
        context.stroke(bass, with: .color(tint.opacity(0.86)), lineWidth: pixel)
    }
}

struct TrackWaveformCanvas: View {
    let wave: SourceWaveform
    let range: Range<Double>
    let grid: BeatGrid?
    let cue: Double?
    let lastKick: Double?
    let selection: Range<Double>?
    var playhead: Double? = nil
    var tint: Color = .brand
    var detail = false
    var mixPoint: Double? = nil
    var shadePlayed = false

    var body: some View {
        WaveformTrace(wave: wave, range: range, tint: tint, detail: detail)
            .equatable()
            .overlay { markers }
            .background(.secondary.opacity(0.09))
            .clipShape(.rect(cornerRadius: detail ? 4 : 2))
    }

    private var markers: some View {
        Canvas { context, size in
            let span = range.upperBound - range.lowerBound
            guard size.width > 0, span > 0 else { return }
            func x(_ time: Double) -> CGFloat { (time - range.lowerBound) * size.width / span }
            if let grid, grid.bpm.isFinite, (20...300).contains(grid.bpm), grid.firstBeat.isFinite {
                let start = grid.beatIndex(at: range.lowerBound)
                let end = grid.beatIndex(at: range.upperBound)
                for beat in start...end {
                    let bar = beat.isMultiple(of: grid.beatsPerBar)
                    let pos = x(grid.beatTime(beat))
                    context.fill(Path(CGRect(x: pos, y: 0, width: bar ? 1.5 : 1, height: size.height)),
                                 with: .color(.primary.opacity(bar ? 0.8 : 0.30)))
                }
            }
            for (time, color) in [(cue, Color.orange), (lastKick, Color.pink), (mixPoint, Color.brand)] {
                guard let time, range.contains(time) else { continue }
                let pos = min(x(time), max(0, size.width - 1.5))
                context.fill(Path(CGRect(x: pos, y: 0, width: 1.5, height: size.height)), with: .color(color))
                var flag = Path()
                flag.move(to: CGPoint(x: pos, y: 0))
                flag.addLine(to: CGPoint(x: pos + (pos + 8 <= size.width ? 8 : -8), y: 0))
                flag.addLine(to: CGPoint(x: pos, y: 6))
                flag.closeSubpath()
                context.fill(flag, with: .color(color))
            }
            if let selection {
                let width = min(size.width, max(2, x(selection.upperBound) - x(selection.lowerBound)))
                let window = CGRect(x: min(size.width - width, x(selection.lowerBound)), y: 0,
                                    width: width, height: size.height)
                context.fill(Path(window), with: .color(.primary.opacity(0.13)))
                context.stroke(Path(window.insetBy(dx: 0.5, dy: 0.5)), with: .color(.primary), lineWidth: 1)
            }
            if let playhead, playhead >= range.lowerBound, playhead <= range.upperBound {
                let pos = min(max(0, x(playhead) - 1), max(0, size.width - 2))
                if shadePlayed {
                    context.fill(Path(CGRect(x: 0, y: 0, width: x(playhead), height: size.height)),
                                 with: .color(tint.opacity(0.2)))
                }
                context.fill(Path(CGRect(x: pos, y: 0, width: 2, height: size.height)), with: .color(.primary))
            }
        }
    }
}
