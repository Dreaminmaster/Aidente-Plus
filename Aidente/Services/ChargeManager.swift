import Defaults
import Foundation
import IOKit.pwr_mgt
import Observation
import UserNotifications
import os.log
import smc_power
import AidenteShared

typealias CalibrationStage = CalibrationProgress

extension CalibrationProgress {
    var title: String {
        switch self {
        case .idle: AidenteL10n.t("空闲", "Idle")
        case .chargingToFull: AidenteL10n.t("校准：充电至 100%", "Calibration: Charging to 100%")
        case .dischargingToLow: AidenteL10n.t("校准：正在放电", "Calibration: Discharging")
        case .rechargingToFull: AidenteL10n.t("校准：重新充电至 100%", "Calibration: Recharging to 100%")
        case .holdingAtFull: AidenteL10n.t("校准：满电保持", "Calibration: Holding at Full")
        case .restoringLimit: AidenteL10n.t("校准：恢复充电上限", "Calibration: Restoring Charge Limit")
        }
    }
}

enum ChargeOperationStatus: Equatable {
    case monitoring
    case charging
    case paused
    case sailing
    case discharging(target: Int)
    case topUp
    case heatProtection
    case sleeping
    case systemCalibration
    case calibration(CalibrationStage)

    var title: String {
        switch self {
        case .monitoring: AidenteL10n.t("只读监测")
        case .charging: AidenteL10n.t("正在充电")
        case .paused: AidenteL10n.t("充电已暂停")
        case .sailing: AidenteL10n.t("巡航中")
        case .discharging(let target):
            AidenteL10n.t("正在放电至 \(target)%", "Discharging to \(target)%")
        case .topUp: AidenteL10n.t("临时充至 100%")
        case .heatProtection: AidenteL10n.t("高温保护")
        case .sleeping: AidenteL10n.t("睡眠保护")
        case .systemCalibration: AidenteL10n.t("macOS 正在校准电池", "macOS Battery Calibration")
        case .calibration(let stage): stage.title
        }
    }
}

@MainActor
@Observable
class ChargeManager {
    var usesNativeChargeLimit: Bool { batteryService.usesNativeChargeLimit }
    var nativeChargeLimits: [Int] { batteryService.nativeChargeLimits }
    private let batteryService: BatteryService

    private var metricsObservation: Task<Void, Never>?
    private var settingsObservation: Task<Void, Never>?
    private var scheduleObservation: Task<Void, Never>?

    private var lastAdapterConnected: Bool?
    private var lastManageChargingEnabled: Bool?
    private var limitPolicy = ChargeLimitPolicy()
    private var lastLEDConfiguration: String?
    private var lastLimit: Int?
    private var lastAutomaticDischarge: Bool?
    private var lastNotifiedChargingState: Bool?
    private var heatProtectionPaused = false
    private var thermalPolicy = HeatProtectionPolicy()
    private var isSystemSleeping = false
    private var isDisablingControl = false
    private struct PowerRequest: Equatable {
        let charging: Bool
        let adapter: Bool
        let managed: Bool
        let stopWhileSleeping: Bool
        let resetOnDisconnect: Bool
        let followNaturalDrift: Bool
        let chargeCeiling: Int
        let rechargeBelow: Int
        func hasSameAwakePowerPolicy(as other: Self) -> Bool {
            charging == other.charging && adapter == other.adapter && managed == other.managed
                && followNaturalDrift == other.followNaturalDrift && chargeCeiling == other.chargeCeiling
                && rechargeBelow == other.rechargeBelow
        }
    }
    private var pendingPowerRequest: PowerRequest?
    private var appliedPowerRequest: PowerRequest?
    private var powerTask: Task<Void, Never>?
    private var verificationTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var lastPowerApplication = Date.distantPast

    private(set) var topUpActive = Defaults[.topUpActive]
    private(set) var forceDischargeActive = false
    private(set) var manualPauseActive = Defaults[.manualPauseActive]
    private(set) var calibrationStage =
        CalibrationStage(rawValue: Defaults[.calibrationStage]) ?? .idle
    private(set) var operationStatus: ChargeOperationStatus = .monitoring
    private(set) var safetyStopReason = Defaults[.lastDischargeSafetyStopReason]
    private var serviceControlError: String?
    private var chargingControlError: String?
    private var adapterControlError: String?

    var automationStateCode: String {
        switch operationStatus {
        case .monitoring: "Exit"
        case .charging: "Charging"
        case .paused, .sleeping: "Pause"
        case .sailing: "Sailing"
        case .discharging: "Discharging"
        case .topUp: "Topup"
        case .heatProtection: "HeatProtect"
        case .calibration, .systemCalibration: "Calibration"
        }
    }
    var chargeLimitOverrideActive: Bool { topUpActive }
    private struct ControlEvent: Encodable {
        let observedAt: Date
        let powerSampleAt: Date?
        let savedLimit: Int
        let requestedTarget: Int?
        let systemPercentage: Int
        let rawCurrentCapacityMilliampHours: Int?
        let rawFullCapacityMilliampHours: Int?
        let batteryCurrentAmps: Double?
        let batteryPowerWatts: Double?
        let adapterConnected: Bool
        let systemReportsCharging: Bool
        let state: String
        let cause: String
        let protectionReason: String?
    }

    @ObservationIgnored private var controlEvents: [ControlEvent] = []
    @ObservationIgnored private var lastEventKey: [String] = []
    @ObservationIgnored private var dischargeProtectionReason: DischargeSafetyPolicy.StopReason?

    func exportControlEvents() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(controlEvents), as: UTF8.self)
    }

    private func recordControlTransition(reason: String? = nil) {
        guard !AidenteRuntime.isUIPreview else { return }
        let now = Date()
        let sample = batteryService.lastPowerSampleDate
        let fresh = sample.map { (-1..<15).contains(now.timeIntervalSince($0)) } ?? false
        let metrics = batteryService.metrics
        let connected = batteryService.adapterMetrics.adapterConnected
        let savedLimit = Defaults[.chargeLimit]
        let request = pendingPowerRequest
        let cause: String
        if let reason { cause = reason }
        else if serviceControlError != nil { cause = "controlServiceError" }
        else if chargingControlError != nil || adapterControlError != nil { cause = "controlRequestError" }
        else if operationStatus == .systemCalibration { cause = "systemCalibrationOverride" }
        else if !fresh { cause = "powerSampleUnavailableOrStale" }
        else if powerFlowError != nil { cause = "powerFlowMismatch" }
        else if powerFlowPending { cause = "waitingForPowerVerification" }
        else { cause = "stateChanged" }
        let key = [operationStatusTitle, cause, String(savedLimit), String(request?.chargeCeiling ?? -1),
                   String(request?.charging ?? false), String(request?.adapter ?? false),
                   String(connected), String(metrics.isCharging), String(isSystemSleeping)]
        guard key != lastEventKey else { return }
        lastEventKey = key
        controlEvents.append(ControlEvent(observedAt: now, powerSampleAt: sample, savedLimit: savedLimit,
            requestedTarget: request?.chargeCeiling, systemPercentage: metrics.batteryPercentage,
            rawCurrentCapacityMilliampHours: metrics.rawCurrentCapacityMilliampHours,
            rawFullCapacityMilliampHours: metrics.rawFullCapacityMilliampHours,
            batteryCurrentAmps: fresh && metrics.batteryCurrent.isFinite ? metrics.batteryCurrent : nil,
            batteryPowerWatts: fresh && metrics.batteryPower.isFinite ? metrics.batteryPower : nil,
            adapterConnected: connected, systemReportsCharging: metrics.isCharging,
            state: operationStatusTitle, cause: cause,
            protectionReason: cause == "dischargeSafetyStop" ? dischargeProtectionReason?.rawValue : nil))
        if controlEvents.count > 128 { controlEvents.removeFirst(controlEvents.count - 128) }
    }

    var controlDiagnostics: [String: String] {
        [
            "sleeping": String(isSystemSleeping),
            "requestedCharging": pendingPowerRequest.map { String($0.charging) } ?? "unknown",
            "requestedAdapter": pendingPowerRequest.map { String($0.adapter) } ?? "unknown",
            "appliedCharging": appliedPowerRequest.map { String($0.charging) } ?? "unverified",
            "appliedAdapter": appliedPowerRequest.map { String($0.adapter) } ?? "unverified",
            "reachedLimit": String(limitPolicy.reachedLimit),
            "automaticDischargeActive": String(limitPolicy.automaticDischargeActive),
            "powerFlowPending": String(powerFlowPending),
            "powerHoldVerified": String(powerHoldVerified),
            "powerDischargeVerified": String(powerDischargeVerified),
        ]
    }
    private var powerFlowError: String?
    private var powerHoldVerified = false
    private var powerDischargeVerified = false

    private var commandError: String? { serviceControlError ?? chargingControlError ?? adapterControlError }
    var controlError: String? { (commandError ?? powerFlowError).map(AidenteL10n.controlError) }
    var dischargeProtectionNotice: String? { safetyStopReason.isEmpty ? nil : safetyStopReason }
    var powerFlowPending: Bool {
        // An explicit OS override suspends our physical hold/resume check;
        // it does not mean the helper or saved policy has disappeared.
        if operationStatus == .systemCalibration { return false }
        guard let request = pendingPowerRequest, request.managed,
              batteryService.adapterMetrics.adapterConnected else { return false }
        let fresh = batteryService.lastPowerSampleDate.map { (-1..<15).contains(Date().timeIntervalSince($0)) } ?? false
        if !request.adapter {
            return appliedPowerRequest != request || !powerDischargeVerified || !fresh
                || batteryService.metrics.isCharging || batteryService.metrics.batteryPower >= -1
        }
        if request.charging {
            return batteryService.metrics.batteryPercentage < request.chargeCeiling
                && (!fresh || appliedPowerRequest != request || !batteryService.metrics.batteryPower.isFinite
                    || batteryService.metrics.batteryPower <= 1)
        }
        return !request.charging && (!powerHoldVerified || !fresh || appliedPowerRequest != request
            || batteryService.metrics.isCharging || !batteryService.metrics.batteryPower.isFinite
            || abs(batteryService.metrics.batteryPower) > 1)
    }
    var chargeResumeRequested: Bool { pendingPowerRequest?.charging == true }
    var dischargeRecoveryText: String? {
        let target = Defaults[.chargeLimit]
        guard operationStatus == .charging, chargeResumeRequested, limitPolicy.isRecoveringDischarge(to: target) else {
            return nil
        }
        return AidenteL10n.t("放电已停止，已请求补充电量至 \(target)%",
                             "Discharge stopped. Requested charging back to \(target)%")
    }
    var operationStatusTitle: String {
        if controlError != nil { return AidenteL10n.t("充电控制未生效") }
        if let dischargeRecoveryText { return dischargeRecoveryText }
        if case .discharging(let target) = operationStatus, powerFlowPending {
            return AidenteL10n.t("放电至 \(target)% · 等待实际功率确认", "Discharge to \(target)% · Verifying power flow")
        }
        if let request = pendingPowerRequest, request.adapter, powerFlowPending {
            return request.charging
                ? AidenteL10n.t("等待系统恢复充电", "Waiting for macOS to resume charging")
                : AidenteL10n.t("等待确认停充和适配器供电", "Verifying charge hold and adapter power")
        }
        if operationStatus == .monitoring, Defaults[.manageCharging],
           !AidenteRuntime.isUIPreview, !batteryService.adapterMetrics.adapterConnected {
            return AidenteL10n.t("电池供电 · 限充待命", "On Battery · Charge Limit Ready")
        }
        return operationStatus.title
    }
    private var sleepAssertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)

    private let logger = Logger(
        subsystem: "com.aidente.app",
        category: "ChargeManager"
    )

    init(batteryService: BatteryService) {
        self.batteryService = batteryService
        startObservingMetrics()
        startObservingSettings()
        startScheduleMonitoring()
    }

    private func startObservingMetrics() {
        metricsObservation = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                self.evaluate(controlState: self.batteryService.controlState)
                await withCheckedContinuation { continuation in
                    withObservationTracking {
                        _ = self.batteryService.controlState
                    } onChange: {
                        Task { @MainActor in
                            continuation.resume()
                        }
                    }
                }
            }
        }
    }

    private func startObservingSettings() {
        settingsObservation = Task { [weak self] in
            for await _ in Defaults.updates(
                [
                    .manageCharging, .sailingMode, .automaticDischarge,
                    .disableSleepUntilChargeLimit,
                    .enableHeatProtectionMode, .manageMagSafeLED, .useHardwarePercentage,
                    .chargeLimit, .sailingModeLimit, .heatProtectionLimit,
                    .heatProtectionMagSafeLEDState, .stopChargingWhenAppClosed,
                    .stopChargingWhileSleeping, .calibrationLowLevel,
                    .calibrationHoldMinutes, .ledBehavior, .blinkLEDWhileDischarging,
                ],
                initial: false
            ) {
                guard let self else { return }
                self.configureHelperDisconnectPolicy()
                self.evaluate(controlState: self.batteryService.controlState)
            }
        }
    }

    private func startScheduleMonitoring() {
        guard !AidenteRuntime.isUIPreview else { return }
        scheduleObservation = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if ConsoleSessionPolicy.currentUserIsActive && !SystemCalibrationService.shared.isActive {
                    for task in ScheduleStore.shared.takeDueTasks() { self.executeScheduledTask(task) }
                }
                self.evaluate(controlState: self.batteryService.controlState)
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private func executeScheduledTask(_ task: ScheduleTask) {
        guard Defaults[.manageCharging] || task.action == .enableLowPower || task.action == .disableLowPower else {
            ScheduleStore.shared.record(task, outcome: "failed", detail: AidenteL10n.t("充电控制尚未启用", "Charging management is disabled")); return
        }
        logger.info("Executing scheduled task: \(task.summary)")
        switch task.action {
        case .setChargeLimit:
            Defaults[.chargeLimit] = min(max(task.value, 20), 100)
            resumeNormalManagement()
        case .startCalibration:
            startCalibration()
        case .topUp:
            startTopUp()
        case .pauseCharging:
            Defaults[.chargeLimit] = max(20, batteryService.metrics.batteryPercentage)
            pauseCharging()
        case .dischargeTo:
            Defaults[.chargeLimit] = min(max(task.value, 20), 100)
            if task.value >= batteryService.metrics.batteryPercentage { resumeNormalManagement() }
            else { startDischarge(to: task.value) }
        case .enableLowPower, .disableLowPower:
            Task {
                do {
                    try await ApplicationActions.shared.energy(task.action == .enableLowPower ? .low : .automatic)
                    ScheduleStore.shared.record(task, outcome: "triggered")
                } catch { ScheduleStore.shared.record(task, outcome: "failed", detail: error.localizedDescription) }
            }
            return
        }
        ScheduleStore.shared.record(task, outcome: "triggered")
    }

    private func evaluate(controlState: BatteryControlState) {
        EnergyModeService.shared.activeSource = controlState.adapterConnected ? .adapter : .battery
        guard !isDisablingControl, ConsoleSessionPolicy.currentUserIsActive else { return }
        guard !AidenteRuntime.isUIPreview else {
            operationStatus = .monitoring
            return
        }

        defer { recordControlTransition() }
        var stateWasCleared = false

        if controlState.adapterConnected != lastAdapterConnected {
            logger.info("Adapter connection changed: \(controlState.adapterConnected)")
            lastAdapterConnected = controlState.adapterConnected
            clearCachedState()
            stateWasCleared = true
        }

        guard !isSystemSleeping else { return } // The daemon owns the sleep transition.

        guard Defaults[.manageCharging], controlState.adapterConnected else {
            if topUpActive, !controlState.adapterConnected {
                setTopUpActive(false)
            }
            if forceDischargeActive, !controlState.adapterConnected {
                forceDischargeActive = false
            }
            operationStatus = .monitoring
            clearControlErrors()
            resetToDefaults()
            return
        }

        guard !ChargingHelperManager.shared.isRunningFromDiskImage else {
            operationStatus = .monitoring
            serviceControlError =
                ChargingHelperManagerError.runningFromDiskImage.localizedDescription
            return
        }

        if lastManageChargingEnabled != true {
            clearDischargeNotice()
            lastManageChargingEnabled = true
            clearCachedState()
            stateWasCleared = true
        }

        let batteryPercentage = controlState.batteryPercentage
        let system = SystemCalibrationService.shared
        system.recordFullSample(full: FullChargeConfirmation.evaluate(
            percentage: batteryPercentage, hardwareFull: batteryService.metrics.isFullyCharged,
            isCharging: batteryService.metrics.isCharging, batteryPower: batteryService.metrics.batteryPower,
            sampleAge: batteryService.lastPowerSampleDate.map { Date().timeIntervalSince($0) }),
            date: batteryService.lastPowerSampleDate, percentage: batteryPercentage, isCharging: batteryService.metrics.isCharging)
        if system.session.canRestorePolicy(preference: Defaults[.afterSystemCalibration], appStage: calibrationStage) {
            system.didContinue()
        }
        if system.isActive && !system.session.canContinue {
            operationStatus = .systemCalibration
            clearControlErrors()
            // Retain the saved ceiling during Apple's override. Do not turn
            // an observed OS calibration into our own charge-to-100 request.
            requestPower(charging: !manualPauseActive && !heatProtectionPaused, adapter: true, managed: true, reason: system.status)
            updateSleepAssertion(shouldPreventSleep: false)
            return
        }
        if system.session.canContinue {
            system.didContinue()
            if !topUpActive {
                if calibrationStage == .idle { Defaults[.calibrationOriginalLimit] = Defaults[.chargeLimit] }
                let continuing = (calibrationStage != .idle && !Defaults[.systemCalibrationRecovery]) || Defaults[.afterSystemCalibration] == .continueCalibration
                Defaults[.systemCalibrationRecovery] = !continuing
                let next = SystemCalibrationFollowUp.stage(current: calibrationStage, preference: Defaults[.afterSystemCalibration])
                setCalibrationStage(next)
                if next != .idle {
                    manualPauseActive = false; Defaults[.manualPauseActive] = false; forceDischargeActive = false
                } else {
                    Defaults[.systemCalibrationRecovery] = false
                }
            }
        }
        advanceCalibrationIfNeeded(batteryPercentage: batteryPercentage)

        var desiredCharging = false
        var desiredAdapter = true
        var desiredLED: MagSafeLEDState?
        var chargingStateReason: String?
        let chargeLimit = Defaults[.chargeLimit]
        if lastLimit != chargeLimit || lastAutomaticDischarge != Defaults[.automaticDischarge] {
            // Turning automation on takes ownership of a running manual drain;
            // turning it off then consistently returns to a normal AC hold.
            if lastAutomaticDischarge != Defaults[.automaticDischarge], Defaults[.automaticDischarge] {
                forceDischargeActive = false
            }
            limitPolicy = ChargeLimitPolicy()
            stateWasCleared = true
            lastLimit = chargeLimit
            lastAutomaticDischarge = Defaults[.automaticDischarge]
        }

        if !manualPauseActive, calibrationStage == .idle, !topUpActive, forceDischargeActive,
           DischargeRequestPolicy.target(limit: chargeLimit, percentage: batteryPercentage) == nil {
            forceDischargeActive = false
            let crossedPreviousTarget = !stateWasCleared && (1..<chargeLimit).contains(batteryPercentage)
                && operationStatus == .discharging(target: chargeLimit)
            limitPolicy.confirmDischargeTargetReached(belowTarget: crossedPreviousTarget ? chargeLimit : nil)
            recordControlTransition(reason: crossedPreviousTarget ? "dischargeStoppedBelowTarget" : "dischargeStoppedAtLimit")
        }

        if manualPauseActive {
            desiredCharging = false
            desiredAdapter = true
            desiredLED = Defaults[.manageMagSafeLED] ? .green : nil
            chargingStateReason = AidenteL10n.t(
                "已手动暂停充电",
                "Charging paused manually"
            )
            operationStatus = .paused
        } else if calibrationStage != .idle {
            applyCalibrationPolicy(
                batteryPercentage: batteryPercentage,
                desiredCharging: &desiredCharging,
                desiredAdapter: &desiredAdapter,
                desiredLED: &desiredLED,
                reason: &chargingStateReason
            )
            operationStatus = .calibration(calibrationStage)
        } else if topUpActive {
            desiredCharging = true
            desiredAdapter = true
            desiredLED = Defaults[.manageMagSafeLED] ? (batteryPercentage >= 100 ? .green : .orange) : nil
            chargingStateReason = AidenteL10n.t(
                "正在临时将电池充至 100%",
                "Temporarily charging the battery to 100%"
            )
            operationStatus = .topUp
        } else if forceDischargeActive {
            let target = min(max(chargeLimit, 20), 100)
            Defaults[.forcedDischargeTarget] = target
            desiredCharging = false
            desiredAdapter = false
            operationStatus = .discharging(target: target)
            chargingStateReason = AidenteL10n.t("正在放电至 \(target)%", "Discharging to \(target)%")
        } else {
            let target = limitPolicy.evaluate(
                percentage: batteryPercentage, limit: chargeLimit,
                sailing: Defaults[.sailingMode], sailingRange: Defaults[.sailingModeLimit],
                automaticDischarge: Defaults[.automaticDischarge], initialize: stateWasCleared
            )
            desiredCharging = target.charging
            desiredAdapter = target.adapter
            desiredLED = Defaults[.manageMagSafeLED] ? (desiredCharging ? .orange : .green) : nil
            operationStatus = !desiredAdapter ? .discharging(target: chargeLimit)
                : desiredCharging ? .charging
                : Defaults[.sailingMode] && batteryPercentage < chargeLimit ? .sailing : .paused
            chargingStateReason = desiredCharging
                ? AidenteL10n.t("正在充电至 \(chargeLimit)%", "Charging to \(chargeLimit)%")
                : AidenteL10n.t("已请求停止充电并保持适配器连接", "Requested charging hold with adapter connected")
        }

        if calibrationStage == .idle {
            applyHeatProtectionIfNeeded(
                temperature: controlState.batteryTemperature,
                desiredCharging: &desiredCharging,
                desiredLED: &desiredLED,
                reason: &chargingStateReason
            )
        } else {
            heatProtectionPaused = false
            thermalPolicy.reset()
        }

        let capabilities = batteryService.deviceCapabilities
        if capabilities.magsafeLEDControl {
            let mode = Defaults[.ledBehavior] == .alwaysOff ? 1 : Defaults[.ledBehavior] == .offDuringSleep ? 2 : 0
            let enabled = Defaults[.manageMagSafeLED]
            let blink = Defaults[.blinkLEDWhileDischarging]
            let configuration = "\(enabled)-\(mode)-\(blink)"
            if configuration != lastLEDConfiguration {
                lastLEDConfiguration = configuration
                Task {
                    do { try await batteryService.configureLED(enabled: enabled, mode: mode, blink: blink) }
                    catch { lastLEDConfiguration = nil }
                }
            }
        }

        requestPower(charging: desiredCharging, adapter: desiredAdapter,
                     managed: true, reason: chargingStateReason)
        if let desiredLED, capabilities.hasMagSafe, capabilities.magsafeLEDControl {
            setLED(state: desiredLED)
        }

        let shouldPreventSleep = (Defaults[.disableSleepUntilChargeLimit] && desiredCharging)
            || calibrationStage != .idle || !desiredAdapter
        updateSleepAssertion(shouldPreventSleep: shouldPreventSleep)
    }

    private func advanceCalibrationIfNeeded(batteryPercentage: Int) {
        let next = calibrationStage.next(
            percentage: batteryPercentage,
            fullChargeConfirmed: FullChargeConfirmation.evaluate(
                percentage: batteryPercentage, hardwareFull: batteryService.metrics.isFullyCharged,
                isCharging: batteryService.metrics.isCharging,
                batteryPower: batteryService.metrics.batteryPower,
                sampleAge: batteryService.lastPowerSampleDate.map { Date().timeIntervalSince($0) }
            ), lowLevel: Defaults[.calibrationLowLevel],
            originalLimit: Defaults[.calibrationOriginalLimit]
        )
        guard next != calibrationStage else { return }
        setCalibrationStage(next)
        Defaults[.calibrationHoldUntil] = 0
        if next == .idle {
            let recovery = Defaults[.systemCalibrationRecovery]
            if !recovery { Defaults[.lastCalibrationCompleted] = Date().timeIntervalSince1970 }
            Defaults[.systemCalibrationRecovery] = false
            sendWorkflowNotification(
                title: recovery ? AidenteL10n.t("系统校准后已恢复上限", "Charge Limit Restored After macOS Calibration") : AidenteL10n.t("电池校准完成", "Battery Calibration Complete"),
                body: AidenteL10n.t("电池已恢复原充电上限。", "The original charge limit has been restored.")
            )
        }
    }

    private func applyCalibrationPolicy(
        batteryPercentage: Int,
        desiredCharging: inout Bool,
        desiredAdapter: inout Bool,
        desiredLED: inout MagSafeLEDState?,
        reason: inout String?
    ) {
        switch calibrationStage {
        case .idle:
            return
        case .chargingToFull, .rechargingToFull:
            desiredCharging = true
            desiredAdapter = true
            desiredLED = Defaults[.manageMagSafeLED] ? .orange : nil
            reason = calibrationStage.title
        case .dischargingToLow:
            desiredCharging = false
            desiredAdapter = false
            desiredLED = Defaults[.manageMagSafeLED] ? .blinkOrangeSlow : nil
            reason = AidenteL10n.t(
                "\(calibrationStage.title)，目标 \(Defaults[.calibrationLowLevel])%",
                "\(calibrationStage.title), target \(Defaults[.calibrationLowLevel])%"
            )
        case .holdingAtFull:
            desiredCharging = false
            desiredAdapter = true
            desiredLED = Defaults[.manageMagSafeLED] ? .green : nil
            reason = calibrationStage.title
        case .restoringLimit:
            desiredCharging = false
            desiredAdapter = batteryPercentage <= Defaults[.calibrationOriginalLimit]
            desiredLED = Defaults[.manageMagSafeLED] ? .blinkOrangeSlow : nil
            reason = AidenteL10n.t(
                "\(calibrationStage.title)，目标 \(Defaults[.calibrationOriginalLimit])%",
                "\(calibrationStage.title), target \(Defaults[.calibrationOriginalLimit])%"
            )
        }
    }

    private func applyHeatProtectionIfNeeded(
        temperature: Double,
        desiredCharging: inout Bool,
        desiredLED: inout MagSafeLEDState?,
        reason: inout String?
    ) {
        heatProtectionPaused = thermalPolicy.shouldPause(
            temperature: temperature, limit: Double(Defaults[.heatProtectionLimit]),
            enabled: Defaults[.enableHeatProtectionMode],
            chargingRequested: desiredCharging, now: Date()
        )
        guard heatProtectionPaused else { return }
        desiredCharging = false
        operationStatus = .heatProtection
        if !temperature.isFinite || temperature <= 0 {
            reason = AidenteL10n.t("正在等待有效的电池温度读数，暂缓充电", "Waiting for a valid battery temperature before charging")
        } else if temperature >= Double(Defaults[.heatProtectionLimit]) {
            reason = AidenteL10n.t("电池温度已达到设定上限，温控暂停中", "Battery temperature reached the configured limit; charging is paused")
        } else {
            reason = AidenteL10n.t("温度已回落，等待温控暂停窗口结束", "Battery has cooled; waiting for the thermal pause window to end")
        }
        if Defaults[.manageMagSafeLED] {
            desiredLED = Defaults[.heatProtectionMagSafeLEDState]
        }
    }

    private func setCalibrationStage(_ stage: CalibrationStage) {
        calibrationStage = stage
        Defaults[.calibrationStage] = stage.rawValue
        logger.info("Calibration stage changed to \(stage.rawValue)")
    }

    private func setTopUpActive(_ active: Bool) {
        topUpActive = active
        Defaults[.topUpActive] = active
    }

    private func clearCachedState() {
        lastLEDConfiguration = nil
        lastNotifiedChargingState = nil
        limitPolicy = ChargeLimitPolicy()
    }

    private func clearDischargeNotice() {
        safetyStopReason = ""
        Defaults[.lastDischargeSafetyStopReason] = ""
        dischargeProtectionReason = nil
    }

    private func resetToDefaults() {
        limitPolicy = ChargeLimitPolicy()
        lastManageChargingEnabled = false
        updateSleepAssertion(shouldPreventSleep: false)
        guard Defaults[.manageCharging] || ChargingHelperManager.shared.isInstalled else { return }
        let capabilities = batteryService.deviceCapabilities
        // Pre-arm sleep protection even when the charger is currently unplugged.
        requestPower(charging: !manualPauseActive || !Defaults[.manageCharging],
                     adapter: true, managed: Defaults[.manageCharging])
        if capabilities.hasMagSafe, capabilities.magsafeLEDControl {
            setLED(state: .reset)
        }
    }

    private func requestPower(charging: Bool, adapter: Bool, managed: Bool, reason: String? = nil) {
        let normalLimit = calibrationStage == .idle && !topUpActive
        let standardCeiling = normalLimit ? min(100, max(20, Defaults[.chargeLimit])) : 100
        let ceiling = usesNativeChargeLimit && !adapter
            ? NativeChargePolicy.dischargeCeiling(standard: standardCeiling, phase: calibrationStage,
                lowLevel: Defaults[.calibrationLowLevel], originalLimit: Defaults[.calibrationOriginalLimit])
            : standardCeiling
        let range = normalLimit && Defaults[.sailingMode] ? max(2, Defaults[.sailingModeLimit]) : 2
        let previousRequest = pendingPowerRequest
        pendingPowerRequest = PowerRequest(
            charging: charging, adapter: adapter, managed: managed,
            stopWhileSleeping: Defaults[.stopChargingWhileSleeping],
            resetOnDisconnect: !Defaults[.stopChargingWhenAppClosed],
            followNaturalDrift: normalLimit && Defaults[.sailingMode] && !manualPauseActive && !heatProtectionPaused,
            chargeCeiling: ceiling, rechargeBelow: max(0, min(ceiling - 1, max(20, ceiling - range)))
        )
        if pendingPowerRequest != previousRequest {
            powerDischargeVerified = false
            powerFlowError = nil
        }
        guard powerTask == nil else { return }
        guard pendingPowerRequest != appliedPowerRequest
            || Date().timeIntervalSince(lastPowerApplication) >= 30 else { return }
        powerTask = Task { [weak self] in
            guard let self else { return }
            defer { powerTask = nil }
            while !Task.isCancelled, let request = pendingPowerRequest {
                do {
                    let response = try await batteryService.applyPowerPolicy(
                        charging: request.charging, adapter: request.adapter, managed: request.managed,
                        stopWhileSleeping: request.stopWhileSleeping,
                        resetOnDisconnect: request.resetOnDisconnect, followNaturalDrift: request.followNaturalDrift,
                        chargeCeiling: request.chargeCeiling, rechargeBelow: request.rechargeBelow
                    )
                    let changed = appliedPowerRequest != request
                    let preserveHold = powerHoldVerified && appliedPowerRequest.map { request.hasSameAwakePowerPolicy(as: $0) } == true
                    appliedPowerRequest = request
                    lastPowerApplication = Date()
                    guard pendingPowerRequest == request else { continue }
                    clearControlErrors()
                    batteryService.scheduleSinglePoll()
                    if let response, !request.adapter, !isSystemSleeping,
                       calibrationStage == .idle, case .discharging(let target) = operationStatus,
                       target == request.chargeCeiling, target == Defaults[.chargeLimit] {
                        let below = response == .dischargeStoppedBelowTarget
                        let control = batteryService.controlState
                        if below && control.batteryPercentage > target {
                            // The daemon already ended the discharge. Wait for
                            // the scheduled poll to catch up to its reading.
                            powerDischargeVerified = false
                            return
                        }
                        forceDischargeActive = false
                        limitPolicy.confirmDischargeTargetReached(belowTarget: below ? target : nil)
                        evaluate(controlState: control)
                        recordControlTransition(reason: below ? "dischargeStoppedBelowTarget" : "dischargeTargetReached")
                        if pendingPowerRequest != request { continue }
                    }
                    if changed { schedulePowerVerification(request, preserveVerifiedHold: preserveHold) }
                } catch {
                    let failureCause: String?
                    switch error as? XPCError {
                    case .helperUnavailable, .timeout: failureCause = "controlServiceError"
                    default: failureCause = nil
                    }
                    defer { recordControlTransition(reason: failureCause) }
                    appliedPowerRequest = nil
                    guard pendingPowerRequest == request else { continue }
                    if error.localizedDescription.contains("DISCHARGE_SAFETY_STOP") {
                        let detail = error.localizedDescription
                        let reason = ["invalidReading", "packReachedTarget", "capacityBudget", "stalled", "previousStop"]
                            .first { detail.contains("DISCHARGE_SAFETY_STOP [\($0)]") }
                            .flatMap(DischargeSafetyPolicy.StopReason.init(rawValue:))
                        dischargeProtectionReason = reason
                        let explanation: String
                        switch reason {
                        case .packReachedTarget:
                            explanation = AidenteL10n.t(
                                "电池组读数到达目标，macOS 电量尚未更新。已停止主动放电，避免继续下降。",
                                "The battery pack reached the target while the macOS percentage lagged. Active discharge stopped to avoid draining further."
                            )
                        case .capacityBudget:
                            explanation = AidenteL10n.t("原始容量已达到安全放电预算，系统电量尚未到点。", "Raw capacity reached the safety budget before the displayed charge reached the target.")
                        case .stalled:
                            explanation = AidenteL10n.t("在限定时间内未检测到持续放电或足够的放电进展。", "Discharge did not begin or make enough progress within the allowed time.")
                        case .invalidReading:
                            explanation = AidenteL10n.t("未取得可用于安全放电的电池读数。", "Battery readings needed for safe discharge were unavailable.")
                        case .previousStop, nil:
                            explanation = AidenteL10n.t("放电已触发安全保护。", "The discharge activated the safety protection.")
                        }
                        let holdRegistered = detail.contains("HOLD_REGISTERED:")
                        let recovery: String
                        if holdRegistered {
                            recovery = AidenteL10n.t("已登记当前电量的保持点，充电管理继续启用。实际电流请看上方状态。",
                                "A hold was registered at the current level. Charge management remains on. See the measured current above.")
                        } else if detail.contains("恢复未确认") {
                            recovery = AidenteL10n.t("原设置尚未确认恢复，请修复控制服务。", "Restoring the prior settings is unconfirmed. Repair the control service.")
                        } else {
                            recovery = AidenteL10n.t("已停止放电并恢复接管前设置。若要继续限充，请重新启用充电管理。", "Discharge stopped and prior settings were restored. Enable charge management again to resume limiting.")
                        }
                        safetyStopReason = explanation + " " + recovery
                        let level = batteryService.metrics.batteryPercentage
                        safetyStopReason = AidenteL10n.t("放电未完成（目标\(request.chargeCeiling)%，当前系统读数\(level)%）。", "Discharge not completed (target \(request.chargeCeiling)%, current system reading \(level)%). ") + safetyStopReason
                        if batteryService.metrics.hasHardwarePercentage {
                            let hardware = batteryService.metrics.hardwareBatteryPercentage
                            safetyStopReason += AidenteL10n.t(" 最近读取的硬件容量换算为\(hardware)%；它与系统百分比使用不同刻度，不能视为已达目标或继续无限放电。", " Latest hardware-capacity ratio: \(hardware)%. It uses a different scale from the system percentage; this is not target completion and discharge cannot continue without a safe bound.")
                        }
                        logger.error("DISCHARGE_STOP_OBSERVED target=\(request.chargeCeiling, privacy: .public) display=\(level, privacy: .public) hardware=\(self.batteryService.metrics.hardwareBatteryPercentage, privacy: .public) batteryW=\(self.batteryService.metrics.batteryPower, privacy: .public)")
                        recordControlTransition(reason: "dischargeSafetyStop")
                        Defaults[.lastDischargeSafetyStopReason] = safetyStopReason
                        forceDischargeActive = false
                        manualPauseActive = false
                        Defaults[.manualPauseActive] = false
                        Defaults[.automaticDischarge] = false
                        setCalibrationStage(.idle)
                        Defaults[.systemCalibrationRecovery] = false
                        verificationTask?.cancel()
                        updateSleepAssertion(shouldPreventSleep: false)
                        if holdRegistered {
                            evaluate(controlState: batteryService.controlState)
                            if pendingPowerRequest != request { continue }
                            break
                        }
                        Defaults[.manageCharging] = false
                    }
                    chargingControlError = AidenteL10n.t(
                        "充电控制未生效：\(error.localizedDescription)",
                        "Charging control did not take effect: \(error.localizedDescription)"
                    )
                    logger.error("POWER_REQUEST_FAILED \(error.localizedDescription, privacy: .public)")
                    lastNotifiedChargingState = nil
                }
                break
            }
        }
    }

    private func schedulePowerVerification(_ request: PowerRequest, preserveVerifiedHold: Bool = false) {
        verificationTask?.cancel()
        powerFlowError = nil
        powerHoldVerified = preserveVerifiedHold
        powerDischargeVerified = false
        guard request.managed else { return }
        verificationTask = Task { [weak self] in
            var verification = ChargeHoldVerification()
            var resumeVerification = ChargeResumeVerification()
            var lastSample: Date?
            var dischargeWasVerified = false
            let started = Date()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                guard let self, pendingPowerRequest == request, !isSystemSleeping else { return }
                await batteryService.refreshPowerForVerification()
                guard !Task.isCancelled, pendingPowerRequest == request, !isSystemSleeping else { return }
                defer { recordControlTransition() }
                if SystemCalibrationService.shared.isActive {
                    verification = ChargeHoldVerification()
                    resumeVerification = ChargeResumeVerification()
                    powerHoldVerified = false
                    powerDischargeVerified = false
                    powerFlowError = nil
                    continue
                }
                guard batteryService.adapterMetrics.adapterConnected else {
                    verification = ChargeHoldVerification()
                    resumeVerification = ChargeResumeVerification()
                    powerHoldVerified = false
                    powerDischargeVerified = false
                    powerFlowError = nil
                    continue
                }
                guard let sampleDate = batteryService.lastPowerSampleDate,
                      sampleDate != lastSample, (-1..<15).contains(Date().timeIntervalSince(sampleDate)) else {
                    verification = ChargeHoldVerification()
                    resumeVerification = ChargeResumeVerification()
                    powerHoldVerified = false
                    powerDischargeVerified = false
                    if Date().timeIntervalSince(started) > 30 {
                        powerFlowError = AidenteL10n.t("未取得新近电池功率，无法确认充电控制是否生效。", "No fresh battery power sample; charging control cannot be confirmed.")
                    }
                    continue
                }
                lastSample = sampleDate
                // PowerUI accepts the limit before the power controller
                // finishes changing direction. Keep the measured flow visible.
                let settlingNativeLimit = usesNativeChargeLimit && Date().timeIntervalSince(started) < 180
                if request.charging {
                    let outcome = resumeVerification.sample(percentage: batteryService.metrics.batteryPercentage,
                        target: request.chargeCeiling, batteryPower: batteryService.metrics.batteryPower,
                        isCharging: batteryService.metrics.isCharging)
                    switch outcome {
                    case .pending: break
                    case .charging:
                        powerFlowError = nil
                        sendChargingStateNotification(charging: true, reason: nil)
                    case .targetReached:
                        powerFlowError = nil
                    case .notCharging, .discharging:
                        powerFlowError = AidenteL10n.t(
                            "已请求充电，但电池尚未实际充电。请检查系统电池设置中的上限或暂停状态，以及充电器连接；控制请求成功不等于已经充电。",
                            "Charging requested, but the battery has not resumed charging. Check the system charge limit or hold and the adapter connection. Command acceptance does not confirm charging.")
                    }
                    continue
                }
                if !request.adapter {
                    let outcome = verification.sample(batteryPower: batteryService.metrics.batteryPower,
                        isCharging: batteryService.metrics.isCharging)
                    powerDischargeVerified = outcome == .discharging
                    dischargeWasVerified = dischargeWasVerified || powerDischargeVerified
                    let waitingForNativeStart = usesNativeChargeLimit && !dischargeWasVerified
                        && Date().timeIntervalSince(started) < DischargeSafetyPolicy.nativeStartGrace
                    switch outcome {
                    case .pending: powerFlowError = nil
                    case .discharging: powerFlowError = nil
                    case .held, .charging:
                        powerFlowError = waitingForNativeStart ? nil : AidenteL10n.t(
                            outcome == .charging
                                ? "已请求放电，但电池仍在充电。系统尚未执行放电；请检查系统校准状态或停止后重试。"
                                : "已请求放电，但电池仍在保持电量。系统尚未执行主动放电，不能视为已经生效。",
                            outcome == .charging
                                ? "Discharge requested, but the battery is still charging. Check system calibration or stop and retry."
                                : "Discharge requested, but the battery is holding its charge. Active discharge has not taken effect.")
                    }
                    continue
                }
                switch verification.sample(batteryPower: batteryService.metrics.batteryPower, isCharging: batteryService.metrics.isCharging) {
                case .pending:
                    powerFlowError = nil
                    if !preserveVerifiedHold || !batteryService.metrics.batteryPower.isFinite { powerHoldVerified = false }
                case .held:
                    powerHoldVerified = true
                    powerFlowError = nil
                    sendChargingStateNotification(charging: false, reason: nil)
                case .charging:
                    powerHoldVerified = false
                    powerFlowError = settlingNativeLimit ? nil : AidenteL10n.t(
                        "已请求暂停，但电池仍持续充电；尚未实现限充保持。",
                        "Charging hold requested, but the battery is still charging."
                    )
                case .discharging:
                    powerHoldVerified = false
                    powerFlowError = settlingNativeLimit ? nil : AidenteL10n.t(
                        "已请求暂停且适配器已连接，但电池仍持续放电。可能受固件或适配器供电能力限制，尚未实现适配器供电保持。",
                        "Hold requested with AC connected, but the battery is still discharging. Firmware or adapter capacity may prevent an AC-powered hold."
                    )
                }
            }
        }
    }

    private func setLED(state: MagSafeLEDState) {
        logger.info("Setting MagSafe LED: \(String(describing: state))")
        Task {
            do {
                try await batteryService.manageMagsafeLED(target: state)
            } catch {
                logger.error("Failed to set LED to \(String(describing: state)): \(error)")
            }
        }
    }

    private func updateSleepAssertion(shouldPreventSleep: Bool) {
        SleepBehaviorService.shared.update(automatic: shouldPreventSleep,
            percentage: batteryService.metrics.batteryPercentage,
            adapterConnected: batteryService.adapterMetrics.adapterConnected)
    }

    private func sendChargingStateNotification(charging: Bool, reason: String?) {
        guard charging != lastNotifiedChargingState else { return }
        lastNotifiedChargingState = charging

        guard !Defaults[.disableNotifications],
            Defaults[.showChargingStatusChangedNotification]
        else { return }

        let content = UNMutableNotificationContent()
        content.title = AidenteL10n.t(
            charging ? "已恢复充电" : "已暂停充电",
            charging ? "Charging Resumed" : "Charging Paused"
        )
        if let reason {
            content.body = reason
        }
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "chargingStateChanged",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { [logger] error in
            if let error {
                logger.error("Failed to deliver notification: \(error)")
            }
        }
    }

    private func sendWorkflowNotification(title: String, body: String) {
        guard !Defaults[.disableNotifications] else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "workflow-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    func startTopUp() {
        guard !SystemCalibrationService.shared.isActive else { return }
        limitPolicy.cancelDischargeRecovery()
        cancelCalibration(reevaluate: false)
        forceDischargeActive = false
        manualPauseActive = false
        Defaults[.manualPauseActive] = false
        setTopUpActive(true)
        evaluate(controlState: batteryService.controlState)
    }

    func stopTopUp() {
        guard !SystemCalibrationService.shared.isActive else { return }
        setTopUpActive(false)
        evaluate(controlState: batteryService.controlState)
    }

    func startCalibration() {
        guard !SystemCalibrationService.shared.isActive else { return }
        limitPolicy.cancelDischargeRecovery()
        Defaults[.systemCalibrationRecovery] = false
        Defaults[.calibrationOriginalLimit] = Defaults[.chargeLimit]
        Defaults[.calibrationHoldUntil] = 0
        setTopUpActive(false)
        forceDischargeActive = false
        manualPauseActive = false
        Defaults[.manualPauseActive] = false
        setCalibrationStage(.chargingToFull)
        evaluate(controlState: batteryService.controlState)
    }

    func cancelCalibration(reevaluate: Bool = true) {
        guard !SystemCalibrationService.shared.isActive else { return }
        Defaults[.systemCalibrationRecovery] = false
        setCalibrationStage(.idle)
        Defaults[.calibrationHoldUntil] = 0
        if reevaluate {
            evaluate(controlState: batteryService.controlState)
        }
    }

    func pauseCharging() {
        guard !SystemCalibrationService.shared.isActive else { return }
        limitPolicy.cancelDischargeRecovery()
        setTopUpActive(false)
        forceDischargeActive = false
        cancelCalibration(reevaluate: false)
        manualPauseActive = true
        Defaults[.manualPauseActive] = true
        evaluate(controlState: batteryService.controlState)
    }

    func resumeNormalManagement() {
        guard !SystemCalibrationService.shared.isActive else { return }
        limitPolicy.cancelDischargeRecovery()
        if Defaults[.manageCharging], !safetyStopReason.isEmpty { clearDischargeNotice() }
        setTopUpActive(false)
        forceDischargeActive = false
        cancelCalibration(reevaluate: false)
        manualPauseActive = false
        Defaults[.manualPauseActive] = false
        evaluate(controlState: batteryService.controlState)
    }

    func startDischarge(to target: Int) {
        guard !SystemCalibrationService.shared.isActive else { return }
        limitPolicy.cancelDischargeRecovery()
        if Defaults[.manageCharging], !safetyStopReason.isEmpty { clearDischargeNotice() }
        let target = min(100, max(20, target))
        Defaults[.chargeLimit] = target
        if target >= batteryService.metrics.batteryPercentage { resumeNormalManagement(); return }
        setTopUpActive(false)
        cancelCalibration(reevaluate: false)
        manualPauseActive = false
        Defaults[.manualPauseActive] = false
        Defaults[.forcedDischargeTarget] = min(max(target, 20), 100)
        forceDischargeActive = true
        evaluate(controlState: batteryService.controlState)
    }

    func toggleChargeLimitOverride() {
        topUpActive ? stopTopUp() : startTopUp()
    }

    func toggleForceDischarge() {
        if forceDischargeActive || limitPolicy.automaticDischargeActive {
            recordControlTransition(reason: "dischargeStoppedByUser")
            Defaults[.automaticDischarge] = false
            resumeNormalManagement()
        } else {
            startDischarge(to: Defaults[.chargeLimit])
        }
    }

    func consoleSessionChanged(active: Bool) {
        powerTask?.cancel()
        verificationTask?.cancel()
        updateSleepAssertion(shouldPreventSleep: false)
        appliedPowerRequest = nil
        pendingPowerRequest = nil
        if active {
            ChargingHelperManager.shared.resumeConsoleSession()
            clearControlErrors()
            clearCachedState()
            checkControlService()
            evaluate(controlState: batteryService.controlState)
        } else {
            ChargingHelperManager.shared.disconnect()
        }
    }

    func prepareForSleep() {
        wakeTask?.cancel()
        isSystemSleeping = true
        verificationTask?.cancel()
        recordControlTransition(reason: "systemWillSleep")
    }

    func resumeFromSleep() {
        appliedPowerRequest = nil
        wakeTask?.cancel()
        wakeTask = Task {
            await batteryService.refreshAfterWake()
            guard !Task.isCancelled else { return }
            isSystemSleeping = false
            recordControlTransition(reason: "systemDidWake")
            checkControlService()
        }
    }

    func configureHelperDisconnectPolicy() {
        guard !AidenteRuntime.isUIPreview else { return }
        guard Defaults[.manageCharging] else { return }
        let resetOnDisconnect = !Defaults[.stopChargingWhenAppClosed]
        Task {
            do {
                try batteryService.setResetOnDisconnect(resetOnDisconnect)
            } catch {
                logger.warning(
                    "Could not update helper disconnect policy: \(error.localizedDescription)"
                )
            }
        }
    }

    func checkControlService() {
        guard !AidenteRuntime.isUIPreview else { return }
        guard Defaults[.manageCharging] else {
            clearControlErrors()
            return
        }
        guard !ChargingHelperManager.shared.isRunningFromDiskImage else {
            serviceControlError =
                ChargingHelperManagerError.runningFromDiskImage.localizedDescription
            return
        }

        Task {
            do {
                try await batteryService.checkChargingHelper()
                clearControlErrors()
                evaluate(controlState: batteryService.controlState)
            } catch {
                serviceControlError = AidenteL10n.t(
                    "后台控制服务未连接：\(error.localizedDescription)",
                    "Background control service is not connected: \(error.localizedDescription)"
                )
            }
        }
    }

    func recheckSystemCalibration() { evaluate(controlState: batteryService.controlState) }

    func retryControlAfterRepair() {
        appliedPowerRequest = nil
        clearControlErrors()
        clearCachedState()
        evaluate(controlState: batteryService.controlState)
        checkControlService()
    }

    // Wait for command acceptance; physical charge-hold verification continues
    // independently using fresh power samples and is never implied here.
    func waitForControlRequest(requiresDischarge: Bool = false) async throws {
        while let task = powerTask { await task.value }
        if let error = commandError { throw XPCError.commandFailed(AidenteL10n.controlError(error)) }
        if requiresDischarge, let notice = dischargeProtectionNotice { throw XPCError.commandFailed(notice) }
    }

    func prepareForCompleteUninstall() async {
        isDisablingControl = true
        scheduleObservation?.cancel(); scheduleObservation = nil
        settingsObservation?.cancel(); settingsObservation = nil
        metricsObservation?.cancel(); metricsObservation = nil
        wakeTask?.cancel()
        verificationTask?.cancel()
        let inFlight = powerTask
        inFlight?.cancel()
        await inFlight?.value
        powerTask = nil
        pendingPowerRequest = nil
        updateSleepAssertion(shouldPreventSleep: false)
    }

    func resumeAfterUninstallFailure(serviceRemoved: Bool) {
        appliedPowerRequest = nil
        clearCachedState()
        if serviceRemoved {
            Defaults[.manageCharging] = false
            appliedPowerRequest = nil
            clearControlErrors()
            operationStatus = .monitoring
            // Keep tasks stopped after partial cleanup so they cannot recreate
            // deleted preferences or submit new policies while the user retries.
            return
        }
        isDisablingControl = false
        startObservingMetrics()
        startObservingSettings()
        startScheduleMonitoring()
    }

    func disableChargingManagement() async throws {
        guard !isDisablingControl else { return }
        isDisablingControl = true
        defer { isDisablingControl = false }
        powerTask?.cancel()
        await powerTask?.value
        // A routine on/off toggle restores the original policy through the
        // already-authorized service. Full removal is a separate App action.
        try await batteryService.restorePowerDefaults()
        Defaults[.manageCharging] = false
        pendingPowerRequest = nil
        appliedPowerRequest = nil
        verificationTask?.cancel()
        powerFlowError = nil
        powerHoldVerified = false
        powerDischargeVerified = false
        clearControlErrors()
        operationStatus = .monitoring
        updateSleepAssertion(shouldPreventSleep: false)
    }

    private func clearControlErrors() {
        serviceControlError = nil
        chargingControlError = nil
        adapterControlError = nil
    }

    func handleAutomationURL(_ url: URL) {
        guard !AidenteRuntime.isUIPreview, ConsoleSessionPolicy.currentUserIsActive, !SystemCalibrationService.shared.isActive else { return }
        let action = url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let value = components?.queryItems?
            .first(where: { $0.name == "value" })?
            .value
            .flatMap(Int.init)

        switch action {
        case "set-limit":
            if let value {
                Defaults[.chargeLimit] = min(max(value, 20), 100)
                resumeNormalManagement()
            }
        case "top-up":
            startTopUp()
        case "calibrate":
            startCalibration()
        case "pause":
            pauseCharging()
        case "discharge":
            startDischarge(to: value ?? Defaults[.chargeLimit])
        case "resume":
            resumeNormalManagement()
        default:
            logger.warning("Ignored unknown automation URL: \(url.absoluteString)")
        }
    }

    func stop() {
        wakeTask?.cancel()
        powerTask?.cancel()
        verificationTask?.cancel()
        metricsObservation?.cancel()
        metricsObservation = nil
        settingsObservation?.cancel()
        settingsObservation = nil
        scheduleObservation?.cancel()
        scheduleObservation = nil
        updateSleepAssertion(shouldPreventSleep: false)
    }
}
