import Foundation
import Testing
@testable import LibraryKit

struct AnalysisPaceTests {
    @Test func batteryGateHasHysteresis() {
        var pace = AnalysisPace()
        // A healthy charge runs.
        #expect(pace.update(onBattery: true, batteryLevel: 25, isCharging: false, lowPowerMode: false, thermal: .nominal) == .run)
        // Below 20 it waits.
        #expect(pace.update(onBattery: true, batteryLevel: 19, isCharging: false, lowPowerMode: false, thermal: .nominal) == .pause(.lowBattery))
        // Back above 20 but below 30: still waiting, so a charge on the line cannot thrash the analysis.
        #expect(pace.update(onBattery: true, batteryLevel: 21, isCharging: false, lowPowerMode: false, thermal: .nominal) == .pause(.lowBattery))
        #expect(pace.update(onBattery: true, batteryLevel: 29, isCharging: false, lowPowerMode: false, thermal: .nominal) == .pause(.lowBattery))
        // 30 releases it.
        #expect(pace.update(onBattery: true, batteryLevel: 30, isCharging: false, lowPowerMode: false, thermal: .nominal) == .run)
        // ... and it stays released on the way back down until 20.
        #expect(pace.update(onBattery: true, batteryLevel: 22, isCharging: false, lowPowerMode: false, thermal: .nominal) == .run)
        #expect(pace.update(onBattery: true, batteryLevel: 19, isCharging: false, lowPowerMode: false, thermal: .nominal) == .pause(.lowBattery))
    }

    @Test func chargingOrACReleasesTheGate() {
        var pace = AnalysisPace()
        _ = pace.update(onBattery: true, batteryLevel: 10, isCharging: false, lowPowerMode: false, thermal: .nominal)
        #expect(pace.batteryHolds)
        // Plugged in: work can run whatever the charge.
        #expect(pace.update(onBattery: true, batteryLevel: 10, isCharging: true, lowPowerMode: false, thermal: .nominal) == .run)
        #expect(!pace.batteryHolds)
        // On power (a desktop, or a Mac on AC): run.
        #expect(pace.update(onBattery: false, batteryLevel: 10, isCharging: false, lowPowerMode: false, thermal: .nominal) == .run)
        // No battery at all.
        #expect(pace.update(onBattery: false, batteryLevel: nil, isCharging: false, lowPowerMode: false, thermal: .nominal) == .run)
    }

    @Test func lowPowerModePausesOnBatteryOnly() {
        var pace = AnalysisPace()
        #expect(pace.update(onBattery: true, batteryLevel: 80, isCharging: false, lowPowerMode: true, thermal: .nominal) == .pause(.lowPowerMode))
        #expect(pace.update(onBattery: false, batteryLevel: 80, isCharging: false, lowPowerMode: true, thermal: .nominal) == .run)
    }

    @Test func thermalSlowsAtFairAndStopsAtSerious() {
        var pace = AnalysisPace()
        #expect(pace.update(onBattery: false, batteryLevel: nil, isCharging: false, lowPowerMode: false, thermal: .fair) == .slow)
        #expect(pace.update(onBattery: false, batteryLevel: nil, isCharging: false, lowPowerMode: false, thermal: .serious) == .pause(.thermal))
        #expect(pace.update(onBattery: false, batteryLevel: nil, isCharging: false, lowPowerMode: false, thermal: .critical) == .pause(.thermal))
        #expect(pace.update(onBattery: false, batteryLevel: nil, isCharging: false, lowPowerMode: false, thermal: .nominal) == .run)
    }

    @Test func heatWinsOverTheBattery() {
        var pace = AnalysisPace()
        // Both say wait: the thermal reason is the one reported.
        #expect(pace.update(onBattery: true, batteryLevel: 5, isCharging: false, lowPowerMode: true, thermal: .serious) == .pause(.thermal))
        // Fair slows even on a healthy battery.
        #expect(pace.update(onBattery: true, batteryLevel: 90, isCharging: false, lowPowerMode: false, thermal: .fair) == .slow)
    }
}
