import Foundation

/// Physical attack offsets for inspecting a particular outgoing overlap after the
/// analyzer has finished. Times are signed microseconds from the absolute beat ID.
public struct TrackBeatEvidence: Hashable, Codable, Sendable {
    public let firstBeat: Int
    public let signedMicroseconds: [Int?]
    public let detectedKickMicroseconds: [Int?]
    public let sampleRate: Double

    public init?(grid: BeatGrid, onsets: [Double], observedKicks: [Double], sampleRate: Double) {
        let period = grid.secondsPerBeat
        guard period.isFinite, period > 0, sampleRate.isFinite, sampleRate > 0 else { return nil }
        func offsets(_ times: [Double], radius: Double) -> [Int: Int] {
            var result: [Int: Int] = [:]
            for time in times {
                guard let beat = Int(exactly: ((time-grid.firstBeat)/period).rounded()) else { continue }
                let offset = time-grid.beatTime(beat)
                guard abs(offset) <= radius else { continue }
                let microseconds = Int((offset*1_000_000).rounded())
                if abs(microseconds) < abs(result[beat] ?? .max) { result[beat] = microseconds }
            }
            return result
        }
        let attacks = offsets(onsets, radius: min(0.12, 0.30*period))
        guard let first = attacks.keys.min(), let last = attacks.keys.max() else { return nil }
        let (span, overflow) = last.subtractingReportingOverflow(first)
        // Avoid allocating dense time ranges for malformed grids and sparse recordings.
        guard !overflow, span < max(1024, 8*attacks.count) else { return nil }
        let kicks = offsets(observedKicks, radius: 0.035)
        self.firstBeat = first
        self.signedMicroseconds = (first...last).map { attacks[$0] }
        self.detectedKickMicroseconds = (first...last).map { kicks[$0] }
        // Quantizing signed offsets to microseconds adds at most one µs to the difference.
        self.sampleRate = 2/(2/sampleRate + 0.000001)
    }

    /// Both indices refer to the absolute beats in the original source grid.
    public func trend(first: Int, last: Int, period: Double, beatsPerBar: Int) -> TimingTrend? {
        let (start, startOverflow) = first.subtractingReportingOverflow(firstBeat)
        let (end, endOverflow) = last.subtractingReportingOverflow(firstBeat)
        guard !startOverflow, !endOverflow, start <= end, signedMicroseconds.indices.contains(start),
              signedMicroseconds.indices.contains(end), detectedKickMicroseconds.count == signedMicroseconds.count,
              (1...32).contains(beatsPerBar), period.isFinite, period > 0, sampleRate.isFinite, sampleRate > 0 else { return nil }
        let points: [(beat: Int, residual: Double)] = (start...end).compactMap { index in
            signedMicroseconds[index].map { (first + (index-start), Double($0)/1_000_000) }
        }
        return TimingTrend.measure(points, first: first, last: last, period: period,
                                   beatsPerBar: beatsPerBar, sampleRate: sampleRate,
                                   detectedEndpoints: (detectedKickMicroseconds[start].map { Double($0)/1_000_000 },
                                                       detectedKickMicroseconds[end].map { Double($0)/1_000_000 }))
    }
}
