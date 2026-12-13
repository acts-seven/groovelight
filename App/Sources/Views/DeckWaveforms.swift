import PlayerCore
import SwiftUI

/// Recent levels from the two audio taps. Source waveforms and beat positions are in the deck view and grid editor.
struct DeckWaveforms: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.05, paused: model.player.state != .playing)) { _ in
            let player = model.player
            VStack(spacing: 2) {
                ForEach(0..<2, id: \.self) { index in
                    let history = player.waveformHistory(deck: index)
                    Canvas { context, size in
                        let envelope = WaveformEnvelope(samples: history, columns: Int(size.width))
                        var bars = Path()
                        for (column, peak) in envelope.peaks.enumerated() where peak > 0 {
                            let height = max(1, min(1, (CGFloat(peak) * 7).squareRoot()) * size.height)
                            bars.addRect(CGRect(x: CGFloat(column), y: (size.height - height) / 2,
                                                width: 0.8, height: height))
                        }
                        context.fill(bars, with: .color(index == player.activeDeckIndex ? .brand : .secondary))
                    }
                    .frame(width: 58, height: 9)
                }
            }
        }
        .accessibilityHidden(true)
        .help("Live deck levels")
    }
}
