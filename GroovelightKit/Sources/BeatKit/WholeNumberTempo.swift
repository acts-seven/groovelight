import Foundation

/// A prior applied after fitting tempo, using source attacks that did not train the
/// fine fit. All timing differences are seconds. Locked grids retain their value.
public struct WholeNumberTempo: Equatable, Codable, Sendable {
    public enum Decision: String, Codable, Sendable {
        case alreadyWhole, selectedWhole, locked, unstable, insufficientEvidence
        case accumulatedDifference, fractionalFitsBetter
    }

    public let fittedBPM: Double
    public let wholeBPM: Double
    public var decision: Decision
    public var landmarkMethod: String?
    public var projectedDifference: Double?
    public var fittedTrend: Double?
    public var wholeTrend: Double?
    public var comparisonUncertainty: Double?
    public var worstSectionLossIncrease: Double?

    public static func compare(grid: BeatGrid, stability: GridStability, firstKick: Double?, lastKick: Double?,
                               onsets: [Double], sampleRate: Double) -> Self {
        let whole = grid.bpm.rounded()
        var result = Self(fittedBPM: grid.bpm, wholeBPM: whole, decision: .insufficientEvidence)
        if grid.isLocked { result.decision = .locked; return result }
        if stability != .stable { result.decision = .unstable; return result }
        guard grid.bpm.isFinite, (20...400).contains(grid.bpm), grid.firstBeat.isFinite, (1...32).contains(grid.beatsPerBar) else { return result }
        if grid.bpm == whole { result.decision = .alreadyWhole; return result }
        guard let first = firstKick, let last = lastKick, first.isFinite, last.isFinite,
              last > first, sampleRate.isFinite, sampleRate > 0 else { return result }
        let span = last-first, fittedPeriod = grid.secondsPerBeat
        let count = span/fittedPeriod
        let accumulated = abs(60/whole - fittedPeriod)*count
        result.projectedDifference = accumulated
        guard accumulated <= 0.001 else { result.decision = .accumulatedDifference; return result }
        guard count >= Double(16*grid.beatsPerBar-1) else { return result }

        var alternative = grid
        alternative.bpm = whole
        guard let fitted = TimingTrend.throughLast(grid: grid, firstKick: first, lastKick: last,
                                                   onsets: onsets, sampleRate: sampleRate),
              let integer = TimingTrend.throughLast(grid: alternative, firstKick: first, lastKick: last,
                                                    onsets: onsets, sampleRate: sampleRate),
              fitted.firstBeat == integer.firstBeat, fitted.lastBeat == integer.lastBeat,
              fitted.verified || integer.verified else { return result }
        let uncertainty = min(0.001, max(fitted.uncertainty, integer.uncertainty))
        result.fittedTrend = fitted.projectedDrift
        result.wholeTrend = integer.projectedDrift
        result.comparisonUncertainty = uncertainty
        guard integer.verified,
              abs(integer.projectedDrift) <= abs(fitted.projectedDrift)+uncertainty,
              abs(integer.endpointChange) <= abs(fitted.endpointChange)+uncertainty,
              abs(integer.firstToLastResidualChange) <= abs(fitted.firstToLastResidualChange)+uncertainty,
              abs(integer.detectedEndpointChange ?? .infinity) <= abs(fitted.detectedEndpointChange ?? 0)+uncertainty else {
            result.decision = .fractionalFitsBetter
            return result
        }

        // Compare identical numbered attacks in the opening, two interior passages
        // and the final quarter. Reassigning observations could hide a phase shift.
        var matched: [Int: Double] = [:]
        for time in onsets {
            guard let beat = Int(exactly: ((time-grid.firstBeat)/fittedPeriod).rounded()),
                  (fitted.firstBeat...fitted.lastBeat).contains(beat) else { continue }
            let expected = grid.beatTime(beat)
            if abs(time-expected) <= 0.035, abs(time-expected) < abs((matched[beat] ?? .infinity)-expected) {
                matched[beat] = time
            }
        }
        var errors = [[(Double, Double)]](repeating: [], count: 4)
        for (beat,time) in matched {
            let quarter = min(3, Int(4*Double(beat-fitted.firstBeat)/Double(fitted.lastBeat-fitted.firstBeat)))
            errors[quarter].append((abs(time-grid.beatTime(beat)), abs(time-alternative.beatTime(beat))))
        }
        var worst = -Double.infinity
        for section in errors {
            guard section.count >= 8 else { return result }
            let index = section.count/2
            let fitLoss = section.map(\.0).sorted()[index]
            let wholeLoss = section.map(\.1).sorted()[index]
            worst = max(worst, wholeLoss-fitLoss)
        }
        result.worstSectionLossIncrease = worst
        result.decision = worst <= uncertainty ? .selectedWhole : .fractionalFitsBetter
        return result
    }
}
