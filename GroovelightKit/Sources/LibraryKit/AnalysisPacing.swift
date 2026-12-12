import Foundation

/// How hard the machine is working, on the scale background tempo analysis cares about.
/// (`ProcessInfo.ThermalState` is a Foundation type; this keeps the decision logic testable in LibraryKit.)
public enum ThermalPressure: Sendable, Equatable {
    case nominal
    case fair
    case serious
    case critical
}

/// Whether background tempo analysis should run, run gently or wait, from the battery and the heat.
///
/// The battery gate has hysteresis: it pauses below 20% but resumes only at 30% or when charging, so a
/// charge sitting on the line does not start and stop the analysis over and over. Heat wins over the
/// battery: at `.serious` or `.critical` analysis waits however much charge is left.
public struct AnalysisPace: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        /// Full speed.
        case run
        /// Keep going, but gently: low priority and a pause between songs.
        case slow
        /// Wait: the machine needs the resources more than the backlog does.
        case pause(Reason)
    }

    public enum Reason: Sendable, Equatable {
        case lowBattery
        case lowPowerMode
        case thermal
    }

    /// Below this charge, on battery, analysis waits.
    public static let pauseBelow = 20
    /// At this charge (or when charging) it goes again: the gap is what stops the thrashing.
    public static let resumeAbove = 30

    /// Whether the battery alone is holding the analysis back. Sticky between the two thresholds.
    public private(set) var batteryHolds = false

    public init() {}

    /// Feeds the current state in and returns what the analysis should do right now.
    public mutating func update(onBattery: Bool, batteryLevel: Int?, isCharging: Bool,
                                lowPowerMode: Bool, thermal: ThermalPressure) -> Decision {
        // Hysteresis: only a charge that is clearly low starts the hold; charging or a healthy charge ends it.
        if !onBattery || isCharging || (batteryLevel ?? 100) >= Self.resumeAbove {
            batteryHolds = false
        } else if let batteryLevel, batteryLevel < Self.pauseBelow {
            batteryHolds = true
        }

        switch thermal {
        case .serious, .critical:
            return .pause(.thermal)
        case .fair:
            return .slow
        case .nominal:
            break
        }
        if batteryHolds { return .pause(.lowBattery) }
        // Low Power Mode is the system asking for less work: honor it while the Mac is on its battery.
        if lowPowerMode, onBattery { return .pause(.lowPowerMode) }
        return .run
    }
}
