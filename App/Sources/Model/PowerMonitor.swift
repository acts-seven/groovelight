import Foundation
import IOKit.ps

/// Where the Mac gets its power, for work that should not drain a battery.
/// A Mac without a battery (a desktop) reads as on power.
enum PowerMonitor {
    struct State: Sendable {
        var onBattery = false
        /// Charge in percent, when there is a battery.
        var batteryLevel: Int?
    }

    /// The internal battery's state right now (cheap: one IOKit snapshot).
    static func source() -> State {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return State()
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            let onBattery = (description[kIOPSPowerSourceStateKey] as? String) == kIOPSBatteryPowerValue
            let current = description[kIOPSCurrentCapacityKey] as? Int
            let maximum = description[kIOPSMaxCapacityKey] as? Int
            let level = if let current, let maximum, maximum > 0 {
                Int((Double(current) / Double(maximum) * 100).rounded())
            } else {
                nil as Int?
            }
            return State(onBattery: onBattery, batteryLevel: level)
        }
        return State()
    }
}
