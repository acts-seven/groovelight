import Foundation
import IOKit.ps
import LibraryKit

/// Where the Mac gets its power, and how much is left, for work that should not drain a battery.
/// A Mac without a battery (a desktop) reads as on power. Changes are delivered, not polled.
enum PowerMonitor {
    struct State: Sendable, Equatable {
        var onBattery = false
        /// Charge in percent, when there is a battery.
        var batteryLevel: Int?
        /// Seconds until empty (on battery) or full (charging); nil when unknown or there is no battery.
        var secondsRemaining: Int?
        var isCharging = false
        var isLowPowerMode = false
    }

    /// The internal battery's state right now (cheap: one IOKit snapshot).
    static func source() -> State {
        var state = State(isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return state
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            state.onBattery = (description[kIOPSPowerSourceStateKey] as? String) == kIOPSBatteryPowerValue
            state.isCharging = description[kIOPSIsChargingKey] as? Bool ?? false
            let current = description[kIOPSCurrentCapacityKey] as? Int
            let maximum = description[kIOPSMaxCapacityKey] as? Int
            state.batteryLevel = if let current, let maximum, maximum > 0 {
                Int((Double(current) / Double(maximum) * 100).rounded())
            } else {
                nil as Int?
            }
            // IOKit reports minutes; -1 (or absent) means it is still estimating.
            let minutes = state.onBattery
                ? description[kIOPSTimeToEmptyKey] as? Int
                : description[kIOPSTimeToFullChargeKey] as? Int
            state.secondsRemaining = if let minutes, minutes > 0 { minutes * 60 } else { nil }
            return state
        }
        return state
    }

    /// Every change that matters to background work, as it happens: AC plugged or pulled, the charge
    /// changed (low battery included), the time remaining was updated, or Low Power Mode was toggled.
    /// IOPS delivers the power events; Foundation delivers Low Power Mode. The stream yields the current
    /// state first and ends when the consuming task is cancelled.
    static func updates() -> AsyncStream<State> {
        AsyncStream { continuation in
            continuation.yield(source())
            let watcher = PowerWatcher(continuation)
            watcher.start()
            continuation.onTermination = { _ in watcher.stop() }
        }
    }
}

/// How hot the Mac is, for work that should not push a Mac that is already struggling.
enum ThermalMonitor {
    /// `ProcessInfo`'s thermal state on the analysis's own scale.
    static var pressure: ThermalPressure {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .serious
        }
    }
}

/// Holds the stream's continuation and the system observers that feed it. The IOPS callback is a C
/// function pointer and cannot capture, so it reaches this through its context pointer; the
/// termination closure keeps it alive until the stream ends, then removes the source.
private final class PowerWatcher: @unchecked Sendable {
    private let continuation: AsyncStream<PowerMonitor.State>.Continuation
    private var source: CFRunLoopSource?
    private var lowPower: (any NSObjectProtocol)?

    init(_ continuation: AsyncStream<PowerMonitor.State>.Continuation) {
        self.continuation = continuation
    }

    func start() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
            guard let context else { return }
            let watcher = Unmanaged<PowerWatcher>.fromOpaque(context).takeUnretainedValue()
            watcher.continuation.yield(PowerMonitor.source())
        }
        source = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode) }
        lowPower = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            self?.continuation.yield(PowerMonitor.source())
        }
    }

    func stop() {
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
            self.source = nil
        }
        if let lowPower {
            NotificationCenter.default.removeObserver(lowPower)
            self.lowPower = nil
        }
    }
}
