import Foundation
import AidenteShared

final class Registers: NativeChargeRegisters {
    var preferences = NativeChargePreferences(limit: 96, featureState: 1)
    var effective = 96
    var writes: [NativeChargePreferences] = []
    var lostWrites = 0
    var queued: NativeChargePreferences?
    var delayed = false
    var broken = false
    var releaseCount = 0
    func releaseLimit() throws {
        if broken { throw CocoaError(.fileWriteUnknown) }
        releaseCount += 1; effective = 100
    }
    func readPreferences() throws -> NativeChargePreferences { preferences }
    func writePreferences(_ value: NativeChargePreferences) throws {
        writes.append(value)
        if broken { throw CocoaError(.fileWriteUnknown) }
        if lostWrites > 0 { lostWrites -= 1; return }
        preferences = value
        if delayed { queued = value }
        else if value.featureState == 1 { effective = value.limit ?? 100 }
    }
    func effectiveLimit() throws -> Int { effective }
    func waitForApplication() {
        if let queued {
            if queued.featureState == 1 { effective = queued.limit ?? 100 }
            self.queued = nil
        }
    }
}
@main struct NativeChargePolicyTests {
    static func main() throws {
        var count = 0
        func check(_ condition: Bool, _ name: String) { precondition(condition, name); count += 1 }
        var request = ChargingPowerPolicy()
        request.managed = true; request.adapter = true; request.charging = true
        for ceiling in 20...100 {
            request.chargeCeiling = ceiling
            for level in 1...100 {
                var policy = NativeChargePolicy()
                let target = policy.target(policy: request, percentage: level, externalConnected: true)!
                check(target >= level, "A normal limit must never deliberately discharge an above-limit battery")
                check(level < ceiling ? target == ceiling : target == level, "Charge to requested level or hold at current level")
            }
        }
        request.chargeCeiling = 95; request.charging = false
        var policy = NativeChargePolicy()
        check(policy.target(policy: request, percentage: 96, externalConnected: true) == 96, "Above-limit hold captures published percentage")
        check(policy.target(policy: request, percentage: 94, externalConnected: true) == 96, "No chasing falling readings")
        check(policy.target(policy: request, percentage: 99, externalConnected: true) == 99, "An outside override cannot become an unwanted discharge")
        _ = policy.target(policy: request, percentage: 94, externalConnected: false)
        check(policy.target(policy: request, percentage: 94, externalConnected: true) == 94, "Replug captures a new hold")
        request.charging = true; request.stopWhileSleeping = true; request.sleeping = true
        check(policy.target(policy: request, percentage: 92, externalConnected: true) == 92, "Sleep has its own hold")
        request.sleeping = false
        check(policy.target(policy: request, percentage: 92, externalConnected: true) == 95, "Awake charging does not inherit a sleep hold")
        request.followNaturalDrift = true; request.charging = false
        check(policy.target(policy: request, percentage: 94, externalConnected: true) == 94, "Sailing starts at the current level")
        check(policy.target(policy: request, percentage: 93, externalConnected: true) == 93, "Sailing follows natural drift instead of recharging to an old hold")
        request.charging = true
        check(policy.target(policy: request, percentage: 90, externalConnected: true) == 95, "Sailing resumes up to the upper target at the lower threshold")
        request.followNaturalDrift = false; request.charging = false
        request.adapter = false
        check(policy.target(policy: request, percentage: 99, externalConnected: true) == 95, "Only explicit discharge permits a lower target")
        request.managed = false
        check(policy.target(policy: request, percentage: 99, externalConnected: true) == nil, "Disabled management restores original state")

        check(NativeChargePolicy.dischargeCeiling(standard: 100, phase: .dischargingToLow, lowLevel: 10, originalLimit: 80) == 10, "Calibration low stage must not send a full-charge target")
        check(NativeChargePolicy.dischargeCeiling(standard: 100, phase: .restoringLimit, lowLevel: 10, originalLimit: 73) == 73, "Calibration recovery uses the saved limit")
        check(NativeChargePolicy.dischargeCeiling(standard: 64, phase: .idle, lowLevel: 10, originalLimit: 73) == 64, "Normal discharge retains its explicit target")
        let registers = Registers()
        let controller = NativeChargeTransaction(registers: registers)
        let original = try controller.snapshot()
        try controller.set(96)
        check(registers.writes.isEmpty, "An already-applied non-five-point hold is idempotent")
        registers.delayed = true
        try controller.set(79)
        check(registers.effective == 79 && registers.preferences == .managed(79), "Delayed sub80 application is verified")
        try controller.replace(original)
        check(registers.effective == 96 && registers.preferences == original.preferences, "Original non-five-point setting restored")
        let missing = NativeChargeSnapshot(preferences: .init(limit: nil, featureState: nil), effectiveLimit: 100)
        try controller.replace(missing)
        check(registers.preferences.limit == nil && registers.preferences.featureState == nil, "Absent original preferences are deleted, not replaced by defaults")
        check(registers.releaseCount == 1 && registers.effective == 100, "Restoring disabled state must unregister powerd policy, not only edit preferences")
        try controller.replace(missing)
        check(registers.releaseCount == 2, "Already-disabled UI state must still unregister a potentially stale kernel policy")
        try controller.replace(original)
        registers.lostWrites = 1
        do { try controller.set(80); preconditionFailure("Lost write reported success") }
        catch { count += 1 }
        check(registers.preferences == original.preferences && registers.effective == 96, "Failed application restores both preferences and effective state")
        registers.broken = true
        do { try controller.set(80); preconditionFailure("Broken rollback reported success") }
        catch NativeChargeError.rollbackFailed { count += 1 }
        catch { preconditionFailure("Rollback failure was hidden") }
        for value in [-1,0,101,256] {
            let before = registers.writes.count
            do { try controller.set(value); preconditionFailure("Invalid input accepted") }
            catch NativeChargeError.invalidLimit { count += 1 }
            check(registers.writes.count == before, "Invalid limit has no write side effect")
        }
        let energy = ProcessEnergyReading(processStart: 10, nanojoules: 1_000_000_000, uptime: 10)
        check(ProcessEnergyReading(processStart: 10, nanojoules: 3_000_000_000, uptime: 14).averageWatts(since: energy) == 0.5, "Nanoujoules and elapsed seconds produce watts")
        check(ProcessEnergyReading(processStart: 11, nanojoules: 3_000_000_000, uptime: 14).averageWatts(since: energy) == nil, "PID reuse cannot attribute another process's energy")
        check(ProcessEnergyReading(processStart: 10, nanojoules: 0, uptime: 14).averageWatts(since: energy) == nil, "Counter resets do not underflow")
        check(ProcessEnergyReading(processStart: 10, nanojoules: 3_000_000_000, uptime: 80).averageWatts(since: energy) == nil, "Stale averages are discarded")
        check(ProcessEnergyReading(processStart: 10, nanojoules: 3_000_000_000, uptime: .nan).averageWatts(since: energy) == nil, "Non-finite time is rejected")
        check(ProcessEnergyReading(processStart: 10, nanojoules: 1_000_000_000, uptime: 14).averageWatts(since: energy) == 0, "Idle intervals are valid zero watts")
        var safety = DischargeSafetyPolicy()
        let start = Date(timeIntervalSince1970: 1000)
        check(!safety.mustStop(managed: true, dischargeRequested: true, target: 80, displayed: 82, raw: 81, now: start), "A bounded discharge may begin")
        check(!safety.mustStop(managed: true, dischargeRequested: true, target: 80, displayed: 83, raw: 81.6, now: start.addingTimeInterval(60)), "Gauge settling may temporarily rise")
        check(!safety.mustStop(managed: true, dischargeRequested: true, target: 80, displayed: 83, raw: 79.5, now: start.addingTimeInterval(500)), "A limited raw change alone does not claim completion")
        check(safety.mustStop(managed: true, dischargeRequested: true, target: 80, displayed: 83, raw: 78.9, now: start.addingTimeInterval(600)), "Stop when raw budget is consumed while the display stays stale")
        let persisted = try JSONDecoder().decode(DischargeSafetyPolicy.self, from: JSONEncoder().encode(safety))
        check(persisted.stopReason == .capacityBudget, "The capacity budget reason survives a restart")
        var restarted = persisted
        check(restarted.isBlocked, "A blocked safety state survives persistence for crash recovery")
        check(restarted.mustStop(managed: true, dischargeRequested: true, target: 80, displayed: 83, raw: 79.2, now: start.addingTimeInterval(700)), "Repeated requests and daemon restarts cannot rearm a blocked target")
        check(!restarted.mustStop(managed: false, dischargeRequested: false, target: 95, displayed: 83, raw: 79.2, now: start.addingTimeInterval(701)), "Explicitly disabling management releases the blocked intent")
        check(!restarted.mustStop(managed: true, dischargeRequested: true, target: 80, displayed: 82, raw: 81, now: start.addingTimeInterval(702)), "A new acknowledged session has a fresh budget")
        check(restarted.mustStop(managed: true, dischargeRequested: true, target: 80, displayed: 82, raw: .nan, now: start.addingTimeInterval(703)), "Missing safety telemetry must stop an active discharge")
        check(restarted.stopReason == .invalidReading, "Missing telemetry has its own stop reason")
        safety.reset()
        check(!safety.mustStop(managed: true, dischargeRequested: true, target: 80, displayed: 82, raw: 82, now: start), "Ordinary progress begins")
        check(!safety.mustStop(managed: true, dischargeRequested: true, target: 80, displayed: 81, raw: 80, now: start.addingTimeInterval(180)), "A fresh lower display reading is real progress")
        check(!safety.mustStop(managed: true, dischargeRequested: true, target: 80, displayed: 80, raw: 79.5, now: start.addingTimeInterval(360)), "Reaching the requested display target completes without a stale-gauge error")
        _ = safety.mustStop(managed: true, dischargeRequested: true, target: 95, displayed: 96, raw: 95.6, now: start)
        check(!safety.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 95, raw: .nan, now: start.addingTimeInterval(30)) && !safety.isBlocked,
            "A confirmed macOS target ends the discharge even if raw capacity briefly disappears")
        check(safety.hasCompleted(target: 95), "Only the confirmed target is marked completed")
        safety = try JSONDecoder().decode(DischargeSafetyPolicy.self, from: JSONEncoder().encode(safety))
        check(!safety.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: .nan, now: start.addingTimeInterval(45)) && safety.hasCompleted(target: 95),
            "A repeated request after daemon restart and gauge rebound does not rearm completed discharge")
        check(!safety.mustStop(managed: true, dischargeRequested: false, target: 95,
            displayed: 96, raw: .nan, now: start.addingTimeInterval(50)) && !safety.hasCompleted(target: 95),
            "Applying a non-discharge policy acknowledges completion")
        check(!safety.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 94, now: start.addingTimeInterval(55)) && !safety.hasCompleted(target: 95),
            "An explicitly restarted discharge still requires the macOS display to reach its target")
        _ = safety.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 95, raw: 94, now: start.addingTimeInterval(60))
        check(!safety.mustStop(managed: true, dischargeRequested: true, target: 94,
            displayed: 95, raw: 94, now: start.addingTimeInterval(65)) && !safety.hasCompleted(target: 95),
            "A new target starts a separate discharge")
        var undershoot = DischargeSafetyPolicy()
        _ = undershoot.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 97, raw: 97, now: start)
        check(!undershoot.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 94, raw: .nan, now: start.addingTimeInterval(30)) && undershoot.completedBelow(target: 95),
            "A fresh reading under the target ends discharge without requiring raw capacity")
        undershoot = try JSONDecoder().decode(DischargeSafetyPolicy.self, from: JSONEncoder().encode(undershoot))
        check(!undershoot.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 97, raw: 94, now: start.addingTimeInterval(35)) && undershoot.completedBelow(target: 95),
            "The daemon remembers an undershoot across a stale sample and restart")
        let legacyCompletion = try JSONDecoder().decode(DischargeSafetyPolicy.self,
            from: Data(#"{"completedTarget":95}"#.utf8))
        check(legacyCompletion.hasCompleted(target: 95) && !legacyCompletion.completedBelow(target: 95),
            "Older snapshots preserve a completed discharge without inventing an undershoot")
        var packEndpoint = DischargeSafetyPolicy()
        let begun = packEndpoint.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 100, raw: 100, now: start, capacity: (4532, 4532),
            nativeCurrentAmps: -0.62, packPercentage: 100)
        check(!begun, "A fresh pack reading above the requested level permits bounded discharge")
        let above = packEndpoint.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 100, raw: 95.8, now: start.addingTimeInterval(500), capacity: (4350, 4548),
            nativeCurrentAmps: -0.61, packPercentage: 96)
        check(!above, "A pack reading above the endpoint cannot stop discharge early")
        let checkpoint = try JSONEncoder().encode(packEndpoint)
        let inconsistent = packEndpoint.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 100, raw: 95.4, now: start.addingTimeInterval(530), capacity: (4341, 4548),
            nativeCurrentAmps: 0.2, packPercentage: 95)
        check(!inconsistent, "The hardware endpoint requires negative measured current")
        packEndpoint = try JSONDecoder().decode(DischargeSafetyPolicy.self, from: checkpoint)
        check(packEndpoint.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 100, raw: 95.4, now: start.addingTimeInterval(530), capacity: (4341, 4548),
            nativeCurrentAmps: -0.61, packPercentage: 95) && packEndpoint.stopReason == .packReachedTarget
            && !packEndpoint.hasCompleted(target: 95),
            "The observed pack transition stops active discharge without claiming 95% on macOS")
        var alreadyBelow = DischargeSafetyPolicy()
        _ = alreadyBelow.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 97, raw: 95, now: start, nativeCurrentAmps: -0.6, packPercentage: 95)
        check(!alreadyBelow.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 97, raw: 94.2, now: start.addingTimeInterval(130), nativeCurrentAmps: -0.6, packPercentage: 94),
            "A pack that was already at the target did not cross it during this request")
        var revisedGauge = DischargeSafetyPolicy()
        _ = revisedGauge.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 100, raw: 100, now: start, capacity: (4456, 4456),
            nativeCurrentAmps: -0.57, packPercentage: 100)
        for elapsed in stride(from: 15, through: 360, by: 15) {
            check(!revisedGauge.mustStop(managed: true, dischargeRequested: true, target: 95,
                displayed: 100, raw: 99, now: start.addingTimeInterval(Double(elapsed)),
                capacity: (4495, 4503), nativeCurrentAmps: -0.57, packPercentage: 99),
                "Repeated measured negative current establishes progress even when capacity is revised up")
        }

        var currentBudget = DischargeSafetyPolicy()
        _ = currentBudget.mustStop(managed: true, dischargeRequested: true, target: 99,
            displayed: 100, raw: 100, now: start, capacity: (4500, 4500), nativeCurrentAmps: -0.9)
        for elapsed in stride(from: 15, to: 180, by: 15) {
            check(!currentBudget.mustStop(managed: true, dischargeRequested: true, target: 99,
                displayed: 100, raw: 100, now: start.addingTimeInterval(Double(elapsed)),
                capacity: (4500, 4500), nativeCurrentAmps: -0.9), "The current-integrated budget has not been spent yet")
        }
        check(currentBudget.mustStop(managed: true, dischargeRequested: true, target: 99,
            displayed: 100, raw: 100, now: start.addingTimeInterval(180),
            capacity: (4500, 4500), nativeCurrentAmps: -0.9) && currentBudget.stopReason == .capacityBudget,
            "A frozen capacity counter cannot bypass the independent current-integrated safety bound")

        var interruptedCurrent = DischargeSafetyPolicy()
        _ = interruptedCurrent.mustStop(managed: true, dischargeRequested: true, target: 99,
            displayed: 100, raw: 100, now: start, capacity: (4500, 4500), nativeCurrentAmps: -0.9)
        check(interruptedCurrent.mustStop(managed: true, dischargeRequested: true, target: 99,
            displayed: 100, raw: 100, now: start.addingTimeInterval(300),
            capacity: (4500, 4500), nativeCurrentAmps: -0.9) && interruptedCurrent.stopReason == .stalled,
            "Discharge cannot count unsampled time as either progress or energy consumed")
        var stalled = DischargeSafetyPolicy()
        check(!stalled.mustStop(managed: true, dischargeRequested: true, target: 94, displayed: 95, raw: 94.5, now: start), "Start a one-point discharge")
        check(!stalled.mustStop(managed: true, dischargeRequested: true, target: 94, displayed: 96, raw: 94.7, now: start.addingTimeInterval(220)), "A temporary rise does not restart the progress timer")
        stalled = try JSONDecoder().decode(DischargeSafetyPolicy.self, from: JSONEncoder().encode(stalled))
        check(stalled.mustStop(managed: true, dischargeRequested: true, target: 94, displayed: 95, raw: 94.4, now: start.addingTimeInterval(300)), "An unchanged gauge and insignificant raw progress must terminate even before capacity budget is consumed")
        check(stalled.stopReason == .stalled, "A stall is distinct from running out of budget")
        var slow = DischargeSafetyPolicy()
        _ = slow.mustStop(managed: true, dischargeRequested: true, target: 94, displayed: 95, raw: 94.5, now: start)
        check(!slow.mustStop(managed: true, dischargeRequested: true, target: 94, displayed: 95, raw: 94.2, now: start.addingTimeInterval(280)), "Meaningful raw progress renews the stall timer")
        check(!slow.mustStop(managed: true, dischargeRequested: true, target: 94, displayed: 94, raw: 94.1, now: start.addingTimeInterval(305)), "An observed target after slow progress is still completion")
        var varyingFull = DischargeSafetyPolicy()
        check(!varyingFull.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 4288.0 / 4495 * 100, now: start, capacity: (4288, 4495)),
            "Use the actual starting capacities for the discharge budget")
        varyingFull = try JSONDecoder().decode(DischargeSafetyPolicy.self, from: JSONEncoder().encode(varyingFull))
        check(varyingFull.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 4241.0 / 4464 * 100, now: start.addingTimeInterval(290), capacity: (4241, 4464)),
            "A falling full-capacity estimate must not conceal exhaustion of the mAh budget")
        check(varyingFull.stopReason == .capacityBudget, "A stale display is not target completion")
        var risingFull = DischargeSafetyPolicy()
        check(!risingFull.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 4260.0 / 4460 * 100, now: start, capacity: (4260, 4460)),
            "Capture a fixed scale for the observed M5 discharge")
        check(!risingFull.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 4230.0 / 4478 * 100, now: start.addingTimeInterval(260), capacity: (4230, 4478)),
            "An increased full-capacity estimate does not consume the 1-point budget")
        check(risingFull.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 4214.0 / 4478 * 100, now: start.addingTimeInterval(320), capacity: (4214, 4478)),
            "A real loss exceeding one point still stops the discharge")
        var changingEstimate = DischargeSafetyPolicy()
        _ = changingEstimate.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 4260.0 / 4460 * 100, now: start, capacity: (4260, 4460))
        check(changingEstimate.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 4260.0 / 4480 * 100, now: start.addingTimeInterval(300), capacity: (4260, 4480))
            && changingEstimate.stopReason == .stalled,
            "A change in the full-capacity estimate alone does not renew the stall timer")
        var missingDisplay = DischargeSafetyPolicy()
        check(missingDisplay.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: -1, raw: 96, now: start, capacity: (4320, 4500)),
            "Missing macOS percentage stops a discharge even when raw capacity is available")
        check(missingDisplay.stopReason == .invalidReading, "An unreadable display is logged as invalid telemetry")
        var waitingForFirmware = DischargeSafetyPolicy()
        check(!waitingForFirmware.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 97, raw: 97, now: start, nativeCurrentAmps: 0),
            "A native discharge can await the first negative sample")
        check(!waitingForFirmware.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 97, raw: 97, now: start.addingTimeInterval(400), nativeCurrentAmps: 0),
            "A native request may start after five minutes at zero current")
        var neverStarted = waitingForFirmware
        check(neverStarted.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 97, raw: 97, now: start.addingTimeInterval(480), nativeCurrentAmps: 0)
            && neverStarted.stopReason == .stalled, "Waiting for firmware is bounded")
        var missingCurrent = waitingForFirmware
        check(missingCurrent.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 97, raw: 97, now: start.addingTimeInterval(401), nativeCurrentAmps: nil),
            "Unknown current cannot extend the ordinary stall limit")
        check(!waitingForFirmware.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 97, raw: 97, now: start.addingTimeInterval(420), nativeCurrentAmps: -0.4),
            "The stall timer starts again once negative current is observed")
        check(waitingForFirmware.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 97, raw: 97, now: start.addingTimeInterval(720), nativeCurrentAmps: 0),
            "A started discharge cannot re-enter the firmware startup allowance")
        var capacityDropsWhileWaiting = DischargeSafetyPolicy()
        _ = capacityDropsWhileWaiting.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 97, raw: 97, now: start, nativeCurrentAmps: 0)
        check(capacityDropsWhileWaiting.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 97, raw: 94.9, now: start.addingTimeInterval(180), nativeCurrentAmps: 0)
            && capacityDropsWhileWaiting.stopReason == .capacityBudget,
            "The startup allowance does not extend the measured capacity budget")
        var sleepingDischarge = DischargeSafetyPolicy()
        _ = sleepingDischarge.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 96, now: start, capacity: (4320, 4500), nativeCurrentAmps: -0.5)
        check(!sleepingDischarge.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: -1, raw: .nan, now: start.addingTimeInterval(60), suspended: true),
            "Sleep hold does not require discharge telemetry")
        sleepingDischarge = try JSONDecoder().decode(DischargeSafetyPolicy.self, from: JSONEncoder().encode(sleepingDischarge))
        check(!sleepingDischarge.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: -1, raw: .nan, now: start.addingTimeInterval(300), suspended: true),
            "Repeated sleep reconciliation keeps the start of suspension")
        check(!sleepingDischarge.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 96, now: start.addingTimeInterval(3600), capacity: (4320, 4500), nativeCurrentAmps: 0),
            "Sleeping for an hour does not spend awake stall time")
        var budgetAfterSleep = sleepingDischarge
        check(budgetAfterSleep.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 94.9, now: start.addingTimeInterval(3661), capacity: (4270, 4500), nativeCurrentAmps: -0.5)
            && budgetAfterSleep.stopReason == .capacityBudget, "Sleep does not grant a fresh capacity budget")
        check(!budgetAfterSleep.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: -1, raw: .nan, now: start.addingTimeInterval(3670), suspended: true)
            && budgetAfterSleep.isBlocked, "Sleep hold does not erase a blocked request")
        check(sleepingDischarge.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 96, now: start.addingTimeInterval(3840), capacity: (4320, 4500), nativeCurrentAmps: 0)
            && sleepingDischarge.stopReason == .stalled, "The remaining stall limit still applies after wake")
        var sleepingBeforeStart = DischargeSafetyPolicy()
        _ = sleepingBeforeStart.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 96, now: start, nativeCurrentAmps: 0)
        _ = sleepingBeforeStart.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: -1, raw: .nan, now: start.addingTimeInterval(60), suspended: true)
        check(!sleepingBeforeStart.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 96, now: start.addingTimeInterval(3600), nativeCurrentAmps: 0),
            "Resuming while awaiting firmware does not use the time asleep as startup grace")
        check(sleepingBeforeStart.mustStop(managed: true, dischargeRequested: true, target: 95,
            displayed: 96, raw: 96, now: start.addingTimeInterval(4020), nativeCurrentAmps: 0),
            "Firmware startup remains bounded by the original awake allowance")
        print("PASS: \(count) native policy, sleep, discharge intent, delayed readback and rollback checks (no hardware writes)")
    }
}
