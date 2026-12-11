/// Packs a scrolling level history into fixed columns, keeping the loudest sample of each column:
/// the player bar's waveforms draw one bar per column instead of one path per sample.
///
/// Columns are mapped by cumulative time, so a history of any length fits the same width; the
/// newest sample always lands in the last column.
public struct WaveformEnvelope {
    /// The loudest level in each column, oldest column first.
    public let peaks: [Float]
    /// The history's whole duration in seconds: what the columns cover.
    public let totalSeconds: Double

    public init(samples: [(level: Float, seconds: Float)], columns: Int) {
        guard columns > 0 else {
            peaks = []
            totalSeconds = 0
            return
        }
        let total = samples.reduce(0.0) { $0 + Double(max(0, $1.seconds)) }
        totalSeconds = total
        var peaks = [Float](repeating: 0, count: columns)
        var elapsed = 0.0
        for sample in samples {
            elapsed += Double(max(0, sample.seconds))
            // Cumulative time after the sample, clamped: the newest sample is in the last column
            // even when it is the only one.
            let column = total > 0
                ? min(columns - 1, max(0, Int(elapsed / total * Double(columns))))
                : columns - 1
            peaks[column] = max(peaks[column], sample.level)
        }
        self.peaks = peaks
    }
}
