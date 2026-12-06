import Foundation
import AidenteShared
import smc_power
import SMCKit

final class SimulatedFirmware: FirmwareLimitRegisters {
    var state = FirmwareChargeLimitState(activation: 0, lower: 0, upper: 0)
    var operations: [String] = []
    var failNextLowerWrite = false
    var ignoreActivation = false
    var denyWrites = false
    func readActivation() throws -> UInt8 { state.activation }
    func readLower() throws -> UInt32 { state.lower }
    func readUpper() throws -> UInt32 { state.upper }
    func writeActivation(_ value: UInt8) throws {
        if denyWrites { throw SMCError.notPrivileged }
        operations.append("active=\(value)")
        if !ignoreActivation { state.activation = value }
    }
    func writeLower(_ value: UInt32) throws {
        operations.append("lower=\(value)")
        if failNextLowerWrite {
            failNextLowerWrite = false
            throw SMCBatteryError.stateVerificationFailed
        }
        state.lower = value
    }
    func writeUpper(_ value: UInt32) throws {
        operations.append("upper=\(value)")
        state.upper = value
    }
}

final class SimulatedBattery: BatteryPowerControlling {
    let capabilities = BatteryCapabilities(inhibitChargeControl: true, forceDischargeControl: true)
    var inhibited = false
    var discharging = false
    var ignoreWrites = false
    var writes: [String] = []
    func getChargingInhibited() throws -> Bool { inhibited }
    func getForceDischarging() throws -> Bool { discharging }
    func setChargingInhibited(_ value: Bool) throws {
        writes.append("inhibit=\(value)")
        if !ignoreWrites { inhibited = value }
    }
    func setForceDischarging(_ value: Bool) throws {
        writes.append("discharge=\(value)")
        if !ignoreWrites {
            discharging = value
            if value { inhibited = false } // Actual SMC coupling.
        }
    }
}

@main struct ChargingRegressionTests {
    static func main() throws {
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            precondition(condition(), name)
            checks += 1
        }
        var normal = ChargeLimitPolicy()
        var firmwareHold = FirmwareHoldPolicy()
        check(firmwareHold.upper(charging: false, ceiling: 60, percentage: 90) == 90, "Above-target hold must not force discharge to configured ceiling")
        check(firmwareHold.upper(charging: false, ceiling: 60, percentage: 55) == 90, "Polling must not chase declining capacity")
        check(firmwareHold.upper(charging: true, ceiling: 80, percentage: 50) == 80, "Resume restores target")
        check(firmwareHold.upper(charging: false, ceiling: 80, percentage: 50) == 50, "Manual pause captures current capacity")
        check(firmwareHold.upper(charging: false, ceiling: 80, percentage: 49) == 50, "Manual hold remains stable")
        firmwareHold.adapterDisconnected()
        check(firmwareHold.upper(charging: false, ceiling: 80, percentage: 45) == 45,
              "Reconnection captures current capacity instead of an obsolete pre-disconnect hold")
        var reached = FirmwareHoldPolicy()
        check(reached.upper(charging: true, ceiling: 60, percentage: 59) == 60, "Below limit still charges to configured limit")
        check(reached.upper(charging: false, ceiling: 60, percentage: 60) == 60, "Reaching limit must hold without raising target")
        check(reached.upper(charging: false, ceiling: 60, percentage: 59) == 60, "Hold must not ratchet down with discharge")
        check(reached.upper(charging: false, ceiling: 50, percentage: 60) == 60, "Lowering target must not discharge battery")
        check(reached.lower(rechargeBelow: 40, upper: 60) == 40, "Capture lower threshold with the hold")
        for target in [23, 60, 35, 50, 20] {
            check(reached.upper(charging: false, ceiling: target, percentage: 59) == 60,
                  "Dragging a paused target must not recapture a rounded-down battery level")
            check(reached.lower(rechargeBelow: max(0, target - 10), upper: 60) == 40,
                  "Dragging must not rewrite the lower endpoint either")
        }
        _ = reached.upper(charging: true, ceiling: 80, percentage: 59)
        check(reached.upper(charging: false, ceiling: 80, percentage: 80) == 80,
              "A new charge cycle captures a new upper threshold")
        check(reached.lower(rechargeBelow: 70, upper: 80) == 70,
              "A new charge cycle applies the latest lower threshold")
        var fractionalHold = FirmwareHoldPolicy()
        check(fractionalHold.upper(charging: false, ceiling: 60, percentage: 54.663355) == 55,
              "The observed 54.66% battery must not get a 54% discharge ceiling")
        check(fractionalHold.upper(charging: false, ceiling: 50, percentage: 54.32) == 55,
              "Rounded hold remains stable when changing the target or reading")
        fractionalHold.adapterDisconnected()
        check(fractionalHold.upper(charging: false, ceiling: 100, percentage: 99.99) == 100,
              "A near-full battery rounds safely to the maximum firmware percentage")
        for percentage in [0.0, 0.1, 20.01, 54.66, 59.999, 60.0, 73.5, 99.999, 100.0] {
            var captured = FirmwareHoldPolicy()
            let upper = captured.upper(charging: false, ceiling: 60, percentage: percentage)
            check(Double(upper) >= percentage && upper <= 100,
                  "A freshly captured hold never places the ceiling below fractional capacity")
        }
        var awake = ChargingPowerPolicy()
        awake.managed = true
        awake.charging = false
        awake.chargeCeiling = 60
        awake.rechargeBelow = 50
        awake.stopWhileSleeping = true
        var separated = FirmwarePowerPolicy()
        check(separated.target(policy: awake, percentage: 74.25, externalConnected: true)
                == .interval(lower: 50, upper: 75), "Capture an awake fractional hold")
        var sleepRequest = awake
        sleepRequest.sleeping = true
        check(separated.target(policy: sleepRequest, percentage: 54.66, externalConnected: true)
                == .interval(lower: 50, upper: 55), "Sleep captures an independent safe boundary")
        check(separated.target(policy: sleepRequest, percentage: 54.32, externalConnected: true)
                == .interval(lower: 50, upper: 55), "Dark-wake/watchdog does not lower the sleep boundary")
        check(separated.target(policy: awake, percentage: 54.32, externalConnected: true)
                == .interval(lower: 50, upper: 75), "Wake restores the saved awake interval, not sleep's lower boundary")
        check(separated.target(policy: sleepRequest, percentage: 53.5, externalConnected: true)
                == .interval(lower: 50, upper: 54), "The next sleep session captures fresh capacity")
        _ = separated.target(policy: awake, percentage: 52.5, externalConnected: false)
        check(separated.target(policy: awake, percentage: 52.5, externalConnected: true)
                == .interval(lower: 50, upper: 53), "Unplugging discards obsolete awake and sleep holds")
        var chargingRequest = awake
        chargingRequest.charging = true
        var sleepDuringCharging = FirmwarePowerPolicy()
        check(sleepDuringCharging.target(policy: chargingRequest, percentage: 54.66, externalConnected: true)
                == .interval(lower: 50, upper: 60), "Normal charging retains the configured 60% ceiling")
        var chargingSleep = chargingRequest
        chargingSleep.sleeping = true
        check(sleepDuringCharging.target(policy: chargingSleep, percentage: 54.66, externalConnected: true)
                == .interval(lower: 50, upper: 55), "Sleep while charging uses a fractional safe hold")
        check(sleepDuringCharging.target(policy: chargingRequest, percentage: 54.32, externalConnected: true)
                == .interval(lower: 50, upper: 60), "Fresh awake charge request restores configured limits")
        check(sleepDuringCharging.target(policy: chargingSleep, percentage: 57.2, externalConnected: true)
                == .interval(lower: 50, upper: 58), "Charging wake also resets the previous sleep snapshot")
        chargingRequest.chargeCeiling = 100
        chargingRequest.rechargeBelow = 98
        check(sleepDuringCharging.target(policy: chargingRequest, percentage: 54.66, externalConnected: true)
                == .unlimited, "Only an actual charge-to-full request permits unlimited charging")
        var pausedAtFull = chargingRequest
        pausedAtFull.charging = false
        check(sleepDuringCharging.target(policy: pausedAtFull, percentage: 54.66, externalConnected: true)
                == .interval(lower: 53, upper: 55), "A pause never disables the firmware limit")
        check(DischargeRequestPolicy.target(limit: 90, percentage: 95) == 90, "95 to 90 uses visible discharge destination")
        check(DischargeRequestPolicy.target(limit: 92, percentage: 95) == 92, "Moving target updates an active manual discharge")
        check(DischargeRequestPolicy.target(limit: 96, percentage: 95) == nil, "Raising target above current battery ends manual discharge")
        check(DischargeRequestPolicy.target(limit: 95, percentage: 95) == nil, "Reaching discharge target ends request")
        check(ChargeLimitInput.parse(" 95 ", allowBelow80: false) == 95, "The typed limit accepts a whole percentage")
        check(ChargeLimitInput.parse("20", allowBelow80: true) == 20, "Below-80 mode accepts its minimum")
        for invalid in ["", "91.5", "invalid", "79", "101", "-95"] {
            check(ChargeLimitInput.parse(invalid, allowBelow80: false) == nil,
                "An invalid typed limit cannot silently change the saved limit: \(invalid)")
        }
        var acknowledgedDischarge = ChargeLimitPolicy()
        _ = acknowledgedDischarge.evaluate(percentage: 97, limit: 95, sailing: false,
            sailingRange: 2, automaticDischarge: true, initialize: true)
        let completion = PowerPolicyReply(rawValue: "DISCHARGE_TARGET_REACHED")
        check(completion == .dischargeTargetReached, "The daemon's completion reply has a stable wire value")
        acknowledgedDischarge.confirmDischargeTargetReached()
        let afterConfirmation = acknowledgedDischarge.evaluate(percentage: 96, limit: 95, sailing: false,
            sailingRange: 2, automaticDischarge: true, initialize: false)
        check(afterConfirmation.adapter && !afterConfirmation.charging,
            "A late app-side sample cannot reactivate an acknowledged discharge")
        for sailing in [false, true] {
            for automatic in [false, true] {
                var recovery = ChargeLimitPolicy()
                _ = recovery.evaluate(percentage: 97, limit: 95, sailing: sailing,
                    sailingRange: 5, automaticDischarge: automatic, initialize: true)
                if !automatic { recovery.confirmDischargeTargetReached(belowTarget: 95) }
                let below = recovery.evaluate(percentage: 94, limit: 95, sailing: sailing,
                    sailingRange: 5, automaticDischarge: automatic, initialize: false)
                check(below.adapter && below.charging && recovery.isRecoveringDischarge(to: 95),
                      "A reporting jump past 95% reconnects and requests charging despite recharge hysteresis")
                let arrived = recovery.evaluate(percentage: 95, limit: 95, sailing: sailing,
                    sailingRange: 5, automaticDischarge: automatic, initialize: false)
                check(arrived.adapter && !arrived.charging && !recovery.isRecoveringDischarge(to: 95),
                      "The correction ends at 95% with an AC hold")
                let ordinaryHold = recovery.evaluate(percentage: 94, limit: 95, sailing: sailing,
                    sailingRange: 5, automaticDischarge: automatic, initialize: false)
                check(ordinaryHold.adapter && !ordinaryHold.charging, "After correction, ordinary recharge hysteresis returns")
            }
        }
        var changedTarget = ChargeLimitPolicy()
        changedTarget.confirmDischargeTargetReached(belowTarget: 95)
        let differentTarget = changedTarget.evaluate(percentage: 94, limit: 93, sailing: false,
            sailingRange: 2, automaticDischarge: false, initialize: true)
        check(differentTarget.adapter && !differentTarget.charging && !changedTarget.isRecoveringDischarge(to: 95),
              "Changing the limit discards the old discharge correction")
        check(PowerPolicyReply(rawValue: "DISCHARGE_STOPPED_BELOW_TARGET") == .dischargeStoppedBelowTarget,
              "The helper reports a skipped target separately from reaching it")
        var contradiction = ChargeHoldVerification()
        _ = contradiction.sample(batteryPower: -10, isCharging: true)
        _ = contradiction.sample(batteryPower: -10, isCharging: true)
        check(contradiction.sample(batteryPower: -10, isCharging: true) == .pending, "Contradictory telemetry confirms neither charging nor discharge")
        _ = contradiction.sample(batteryPower: 0, isCharging: true)
        check(contradiction.sample(batteryPower: 0, isCharging: true) == .pending, "A lone charging flag confirms neither charging nor a hold")
        _ = contradiction.sample(batteryPower: -9, isCharging: false)
        _ = contradiction.sample(batteryPower: -9, isCharging: false)
        _ = contradiction.sample(batteryPower: -9, isCharging: true)
        check(contradiction.sample(batteryPower: -9, isCharging: false) == .pending,
              "A contradictory frame resets the consecutive-sample check")
        check(ChargeTrackMotion.observed(isCharging: false, batteryPower: -10, fresh: true) == .discharging, "Discharge animates outward while the percentage remains unchanged")
        check(ChargeTrackMotion.observed(isCharging: true, batteryPower: 20, fresh: true) == .charging, "Charging animates inward")
        check(ChargeTrackMotion.observed(isCharging: false, batteryPower: 0, fresh: true) == .stopped, "A hold does not animate")
        check(ChargeTrackMotion.observed(isCharging: false, batteryPower: -10, fresh: false) == .stopped, "Stale discharge samples do not animate")
        check(ChargeTrackMotion.observed(isCharging: false, batteryPower: .nan, fresh: true) == .stopped, "Invalid samples do not animate")
        check(ChargeTrackMotion.observed(isCharging: true, batteryPower: 0, fresh: true) == .stopped, "A transitional charging flag cannot animate a zero-watt sample")
        check(ChargeTrackMotion.observed(isCharging: true, batteryPower: -4, fresh: true) == .stopped, "Contradictory discharge and charging data remain unconfirmed")
        check(ObservedBatteryFlow.resolve(reportsCharging: false, watts: 4, fresh: true) == .charging, "Fresh positive power is charging even before the operating-system flag changes")
        check(ObservedBatteryFlow.resolve(reportsCharging: true, watts: 0, fresh: true) == .unconfirmed, "Flag-only charging without measurable power remains unconfirmed")
        var flagOnlyResume = ChargeResumeVerification()
        for _ in 0..<3 {
            check(flagOnlyResume.sample(percentage: 90, target: 95, batteryPower: 0, isCharging: true) == .pending,
                  "A hardware charging flag with zero watts cannot confirm resumed charging")
        }
        var progress = DischargeProgress()
        let now = Date()
        progress.update(requested: true, target: 90, capacity: 4200, batteryPower: -10, date: now, now: now)
        check(progress.consumedMilliampHours == 0 && progress.watts == -10, "Progress captures an actual baseline")
        progress.update(requested: true, target: 90, capacity: 4190, batteryPower: -11, date: now.addingTimeInterval(5), now: now.addingTimeInterval(5))
        check(progress.consumedMilliampHours == 10, "Raw capacity loss remains visible when macOS percent freezes")
        progress.update(requested: true, target: 90, capacity: 4190, batteryPower: -11, date: now.addingTimeInterval(5), now: now.addingTimeInterval(6))
        check(progress.watts == -11, "Unchanged sample does not flicker progress away")
        progress.update(requested: true, target: 90, capacity: 4190, batteryPower: -11, date: now.addingTimeInterval(5), now: now.addingTimeInterval(30))
        check(progress.watts == nil, "A stale sample cannot claim live discharge progress")
        progress.update(requested: true, target: 89, capacity: 4180, batteryPower: -10, date: now.addingTimeInterval(31), now: now.addingTimeInterval(31))
        check(progress.consumedMilliampHours == 0, "Changing the target starts a new progress baseline")
        progress.update(requested: false, target: 89, capacity: 4180, batteryPower: 0, date: now.addingTimeInterval(32), now: now.addingTimeInterval(32))
        check(progress.watts == nil && progress.consumedMilliampHours == nil, "Ending discharge clears its progress")
        progress.update(requested: true, target: 89, capacity: nil, batteryPower: -10, date: now, now: now)
        check(progress.watts == -10 && progress.consumedMilliampHours == nil,
              "Measured power is still visible when raw capacity is missing")
        var displayLag = DischargeProgress()
        func recordDisplay(_ percentage: Int, _ capacity: Int, at elapsed: Double, full: Int = 4500, power: Double = -8) {
            let sample = now.addingTimeInterval(elapsed)
            displayLag.update(requested: true, target: 95, capacity: capacity, batteryPower: power,
                              date: sample, now: sample, displayedPercentage: percentage, fullCapacity: full)
        }
        recordDisplay(100, 4521, at: 0)
        recordDisplay(100, 4480, at: 120)
        check(displayLag.laggingSystemPercentage == nil, "A small capacity correction is not a lag warning")
        recordDisplay(100, 4470, at: 121, full: 4540)
        check(displayLag.laggingSystemPercentage == 100, "The gauge can lag while measured capacity drops during discharge")
        recordDisplay(100, 4470, at: 122, power: 5)
        check(displayLag.laggingSystemPercentage == nil, "Do not label a charging sample as discharge lag")
        recordDisplay(99, 4450, at: 130)
        check(displayLag.laggingSystemPercentage == nil, "A reported percentage change restarts the lag observation")
        recordDisplay(99, 4400, at: 251)
        check(displayLag.laggingSystemPercentage == 99, "Lag can be identified after a later percentage change")
        displayLag.update(requested: true, target: 95, capacity: 4400, batteryPower: -8,
                          date: now.addingTimeInterval(251), now: now.addingTimeInterval(280),
                          displayedPercentage: 99, fullCapacity: 4500)
        check(displayLag.laggingSystemPercentage == nil, "A stale sample cannot sustain a lag warning")
        var resumeFlow = ChargeResumeVerification()
        check(resumeFlow.sample(percentage: 90, target: 95, batteryPower: 0, isCharging: false) == .pending, "A resume request is not proof of charging")
        _ = resumeFlow.sample(percentage: 90, target: 95, batteryPower: 0, isCharging: false)
        check(resumeFlow.sample(percentage: 90, target: 95, batteryPower: 0, isCharging: false) == .notCharging, "Below-target zero-watt battery must not report Charging")
        _ = resumeFlow.sample(percentage: 90, target: 95, batteryPower: 15, isCharging: true)
        _ = resumeFlow.sample(percentage: 90, target: 95, batteryPower: 16, isCharging: true)
        check(resumeFlow.sample(percentage: 90, target: 95, batteryPower: 14, isCharging: true) == .charging, "Real positive flow confirms resumed charging")
        _ = resumeFlow.sample(percentage: 90, target: 95, batteryPower: -8, isCharging: false)
        _ = resumeFlow.sample(percentage: 90, target: 95, batteryPower: -9, isCharging: false)
        check(resumeFlow.sample(percentage: 90, target: 95, batteryPower: -7, isCharging: false) == .discharging, "Battery output is not a successful charging resume")
        check(resumeFlow.sample(percentage: 95, target: 95, batteryPower: 0, isCharging: false) == .targetReached, "A full target does not require continued charging")
        check(resumeFlow.sample(percentage: 100, target: 100, batteryPower: 0, isCharging: false) == .targetReached, "Top Up at100 can stop naturally")
        check(resumeFlow.sample(percentage: 90, target: 95, batteryPower: .nan, isCharging: false) == .pending, "Unknown watts cannot claim resumed charging")
        check(resumeFlow.sample(percentage: -1, target: 95, batteryPower: 0, isCharging: false) == .pending, "Invalid battery level remains unconfirmed")
        var flow = ChargeHoldVerification()
        check(flow.sample(batteryPower: -20) == .pending, "Single discharge sample may be transient")
        check(flow.sample(batteryPower: -18) == .pending, "Require sustained discharge")
        check(flow.sample(batteryPower: -19) == .discharging, "AC attached must not hide sustained discharge")
        check(flow.sample(batteryPower: 0.2) == .pending, "Recovery needs stable samples")
        check(flow.sample(batteryPower: -0.3) == .pending, "Small fluctuations are tolerated")
        check(flow.sample(batteryPower: 0) == .held, "Stable near-zero flow verifies hold")
        _ = flow.sample(batteryPower: 15)
        _ = flow.sample(batteryPower: 16)
        check(flow.sample(batteryPower: 14) == .charging, "Continuing to charge is not a successful hold")
        check(flow.sample(batteryPower: .nan) == .pending, "Invalid power readings reset verification")
        check(!ControlServiceRefreshPolicy.needsRefresh(previous: nil, current: "os:hash"),
              "First registration must not be torn down immediately")
        check(!ControlServiceRefreshPolicy.needsRefresh(previous: "os:hash", current: "os:hash"),
              "Same verified build does not require re-registration")
        check(ControlServiceRefreshPolicy.needsRefresh(previous: "os:old", current: "os:new"),
              "Changed helper requires migration")
        check(ControlServiceRefreshPolicy.needsRefresh(previous: "old:hash", current: "new:hash"),
              "Changed OS requires migration")
        for (index, level) in [79, 80, 81, 80, 79, 78, 79, 77, 78, 80].enumerated() {
            let state = normal.evaluate(percentage: level, limit: 80, sailing: false,
                                        sailingRange: 5, automaticDischarge: true, initialize: index == 0)
            check(state.adapter, "Normal charge overshoot must never force battery power")
            check(state.charging == [true, false, false, false, false, true, true, true, true, false][index],
                  "Hold must survive one/two point fluctuations")
        }
        var explicit = ChargeLimitPolicy()
        for (i, level) in [90, 85, 81, 80, 81, 79].enumerated() {
            let state = explicit.evaluate(percentage: level, limit: 80, sailing: false,
                                          sailingRange: 5, automaticDischarge: true, initialize: i == 0)
            check(state.adapter == (i >= 3), "Explicit automatic discharge stops once and stays stopped")
            check(!state.charging, "Automatic discharge must not charge")
        }
        var disabled = ChargeLimitPolicy()
        check(disabled.evaluate(percentage: 95, limit: 80, sailing: false, sailingRange: 5,
                                automaticDischarge: false, initialize: true).adapter,
              "Disabled auto-discharge always retains adapter power")
        check(ConsoleSessionPolicy.mayControl(caller: 501, console: 501), "Foreground account can control")
        check(!ConsoleSessionPolicy.mayControl(caller: 501, console: 502), "Existing background account connection cannot control")
        check(!ConsoleSessionPolicy.mayControl(caller: 501, console: nil), "Missing console fails closed")
        check(!ConsoleSessionPolicy.mayControl(caller: 501, console: 0), "Login window cannot reassert prior user policy")
        check(ConsoleSessionPolicy.mayControl(caller: 0, console: nil), "Root recovery remains possible")
        var sailing = ChargeLimitPolicy()
        for (i, level) in [78, 76, 75, 74, 79, 80].enumerated() {
            let state = sailing.evaluate(percentage: level, limit: 80, sailing: true, sailingRange: 5,
                                         automaticDischarge: false, initialize: i == 0)
            check(state.adapter, "Sailing must not force discharge")
            check(state.charging == [false, false, true, true, true, false][i], "Sailing recharges at its inclusive lower boundary")
        }
        for start in [74, 75, 76, 80] {
            var fresh = ChargeLimitPolicy()
            let state = fresh.evaluate(percentage: start, limit: 80, sailing: true,
                sailingRange: 5, automaticDischarge: false, initialize: true)
            check(state.charging == (start <= 75), "Fresh sailing/replug respects exact lower boundary")
        }
        for charge in [false, true] {
            for adapter in [false, true] {
                var sleep = ChargingPowerPolicy()
                sleep.managed = true
                sleep.charging = charge
                sleep.adapter = adapter
                sleep.stopWhileSleeping = true
                sleep.sleeping = true
                check(!sleep.effective.charging && sleep.effective.adapter,
                      "Sleep pauses charging and restores AC, even if unplugged before sleep")
                sleep.sleeping = false
                check(sleep.effective.charging == (charge && adapter) && sleep.effective.adapter == adapter,
                      "Fresh awake request restores policy")
            }
        }
        var noSleepOverride = ChargingPowerPolicy()
        noSleepOverride.managed = true
        noSleepOverride.charging = false
        noSleepOverride.sleeping = true
        check(!noSleepOverride.effective.charging, "Manual pause survives sleep with sleep option disabled")

        let hardware = SimulatedBattery()
        hardware.discharging = true
        try hardware.applyPowerState(charging: false, adapter: true)
        check(hardware.writes == ["discharge=false", "inhibit=true"], "Restore adapter BEFORE pausing")
        hardware.writes = []
        try hardware.applyPowerState(charging: false, adapter: true)
        check(hardware.writes.isEmpty, "Stable state must avoid redundant SMC writes")
        try hardware.applyPowerState(charging: false, adapter: false)
        check(hardware.discharging && !hardware.inhibited, "Discharge honors coupled registers")
        hardware.writes = []
        try hardware.applyPowerState(charging: true, adapter: true)
        check(!hardware.discharging && !hardware.inhibited, "Resume leaves adapter connected")
        hardware.ignoreWrites = true
        do {
            try hardware.applyPowerState(charging: false, adapter: true)
            preconditionFailure("Readback must reject ignored firmware writes")
        } catch SMCBatteryError.stateVerificationFailed { checks += 1 }
        let holdRegisters = SimulatedFirmware()
        let holdController = FirmwareChargeLimitController(registers: holdRegisters)
        var aboveTargetHold = FirmwareHoldPolicy()
        let heldUpper = aboveTargetHold.upper(charging: false, ceiling: 60, percentage: 90)
        try holdController.set(lower: 50, upper: heldUpper)
        check(holdRegisters.state == FirmwareChargeLimitState(activation: 2, lower: 50, upper: 90),
              "Above-target hold keeps limit active at current capacity, never disables it or writes 60")
        holdRegisters.operations = []
        let repeatedUpper = aboveTargetHold.upper(charging: false, ceiling: 60, percentage: 89)
        try holdController.set(lower: 50, upper: repeatedUpper)
        check(holdRegisters.operations.isEmpty, "Declining capacity must not cause repeated threshold writes")
        let frozenLower = aboveTargetHold.lower(rechargeBelow: 50, upper: repeatedUpper)
        for target in [40, 23, 60] {
            let upper = aboveTargetHold.upper(charging: false, ceiling: target, percentage: 89)
            let lower = aboveTargetHold.lower(rechargeBelow: target - 10, upper: upper)
            try holdController.set(lower: lower, upper: upper)
            check(lower == frozenLower && holdRegisters.operations.isEmpty,
                  "Slider edits must produce zero firmware writes while paused")
        }
        let firmware = SimulatedFirmware()
        let firmwareControl = FirmwareChargeLimitController(registers: firmware)
        try firmwareControl.set(lower: 75, upper: 80)
        check(firmware.operations == ["active=0", "upper=80", "lower=75", "active=2"],
              "Firmware activation must follow the complete interval")
        firmware.operations = []
        try firmwareControl.set(lower: 75, upper: 80)
        check(firmware.operations.isEmpty, "Stable firmware interval requires no writes")
        let baseline = firmware.state
        firmware.failNextLowerWrite = true
        do {
            try firmwareControl.set(lower: 40, upper: 50)
            preconditionFailure("Partial firmware failure must propagate")
        } catch { checks += 1 }
        check(firmware.state == baseline, "Partial firmware write restores the original interval")
        try firmwareControl.set(lower: 0, upper: 1)
        check(firmware.state.upper == 1 && firmware.state.activation == 2,
              "Low-level codec supports the minimum interval; production policy must not use it to force a hold")
        try firmwareControl.replace(with: baseline)
        check(firmware.state == baseline, "Original system settings restore exactly")
        firmware.denyWrites = true
        do {
            try firmwareControl.set(lower: 20, upper: 30)
            preconditionFailure("Private entitlement denial must not report success")
        } catch SMCError.notPrivileged { checks += 1 }
        check(firmware.state == baseline, "Denied writes leave the original state intact")
        firmware.denyWrites = false
        firmware.state = FirmwareChargeLimitState(activation: 0, lower: 0, upper: 0)
        firmware.ignoreActivation = true
        do {
            try firmwareControl.set(lower: 50, upper: 60)
            preconditionFailure("Ignored firmware activation must fail readback")
        } catch SMCBatteryError.stateVerificationFailed { checks += 1 }
        check(firmware.state == FirmwareChargeLimitState(activation: 0, lower: 0, upper: 0),
              "Ignored activation restores the disabled state")
        for interval in [(-1, 80), (80, 80), (81, 80), (80, 101)] {
            do {
                try firmwareControl.set(lower: interval.0, upper: interval.1)
                preconditionFailure("Invalid firmware interval accepted")
            } catch SMCBatteryError.unsupportedCapability { checks += 1 }
        }
        let encoded = try UInt32(80).encode()
        check(withUnsafeBytes(of: encoded) { Array($0.prefix(4)) } == [80, 0, 0, 0],
              "Firmware percentage codec must be little endian")
        print("PASS: \(checks) charging, sleep, firmware, rollback and readback checks")
    }
}
