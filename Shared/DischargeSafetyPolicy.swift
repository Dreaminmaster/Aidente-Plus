import Foundation

/// A stale user-visible gauge must not turn a bounded discharge into an
/// unbounded wait. Raw capacity is a safety budget, not a substitute UI percent.
public struct DischargeSafetyPolicy: Codable, Equatable {
    public static let nativeStartGrace: TimeInterval = 8 * 60
    public enum StopReason: String, Codable {
        case invalidReading, packReachedTarget, capacityBudget, stalled, previousStop
    }
    private struct Session: Codable, Equatable {
        var target: Int
        var startingDisplay: Int
        var startingRaw: Double
        var lastDisplay: Int
        var lastDisplayChange: Date
        // Optional for recovery snapshots produced by older versions.
        var progressRaw: Double?
        var progressAt: Date?
        var startingCurrentMAh: Double?
        var startingFullMAh: Double?
        var progressCurrentMAh: Double?
        var waitingForCurrentSince: Date?
        var suspendedAt: Date?
        var startingPackPercentage: Int?
        var lastCurrentSampleAt: Date?
        var lastNativeCurrentAmps: Double?
        var integratedDischargeMAh: Double?
        var integratedProgressMAh: Double?
    }
    private var session: Session?
    private var blockedTarget: Int?
    private var completedTarget: Int?
    private var completedBelowTarget: Bool?
    public private(set) var stopReason: StopReason?
    public init() {}
    public var isBlocked: Bool { blockedTarget != nil }
    public func hasCompleted(target: Int) -> Bool { completedTarget == target }
    public func completedBelow(target: Int) -> Bool { hasCompleted(target: target) && completedBelowTarget == true }
    public mutating func reset() {
        session = nil
        blockedTarget = nil
        completedTarget = nil
        completedBelowTarget = nil
        stopReason = nil
    }
    /// True means stop and restore the captured system policy, never "complete".
    public mutating func mustStop(managed: Bool, dischargeRequested: Bool, target: Int,
                                  displayed: Int, raw: Double, now: Date,
                                  capacity: (current: Double, full: Double)? = nil,
                                  nativeCurrentAmps: Double? = nil,
                                  suspended: Bool = false, packPercentage: Int? = nil) -> Bool {
        guard managed && dischargeRequested else { reset(); return false }
        if suspended {
            if session?.target == target, session?.suspendedAt == nil {
                session?.suspendedAt = now
            }
            return false
        }
        if blockedTarget == target {
            if stopReason == nil { stopReason = .previousStop }
            return true
        }
        if blockedTarget != nil { reset() }
        if hasCompleted(target: target) { return false }
        completedTarget = nil
        completedBelowTarget = nil
        // A valid macOS reading at or below the target ends the discharge.
        // Raw capacity is needed to guard continued draining above that target.
        let validDisplay = (0...100).contains(displayed)
        if validDisplay && displayed <= target {
            reset()
            completedTarget = target
            completedBelowTarget = displayed < target
            return false
        }
        guard validDisplay, raw.isFinite, (1...100).contains(raw) else {
            blockedTarget = target
            stopReason = .invalidReading
            return true
        }
        let pack = packPercentage.flatMap { (0...100).contains($0) ? $0 : nil }
        let current = nativeCurrentAmps.flatMap { $0.isFinite ? $0 : nil }
        if session?.target != target {
            session = Session(target: target, startingDisplay: displayed, startingRaw: raw,
                lastDisplay: displayed, lastDisplayChange: now, progressRaw: raw, progressAt: now,
                startingCurrentMAh: capacity?.current, startingFullMAh: capacity?.full,
                progressCurrentMAh: capacity?.current,
                waitingForCurrentSince: current.map { $0 >= -0.08 } == true ? now : nil,
                startingPackPercentage: pack)
        }
        guard var active = session else { return false }
        if let suspendedAt = active.suspendedAt {
            // The firmware was holding during sleep. Preserve the original
            // capacity budget and count only awake time towards time limits.
            let sleepDuration = max(0, now.timeIntervalSince(suspendedAt))
            active.lastDisplayChange.addTimeInterval(sleepDuration)
            active.progressAt = active.progressAt?.addingTimeInterval(sleepDuration)
            active.waitingForCurrentSince = active.waitingForCurrentSince?.addingTimeInterval(sleepDuration)
            active.suspendedAt = nil
            active.lastCurrentSampleAt = nil
            active.lastNativeCurrentAmps = nil
        }
        // A gauge can revise its capacity upward during actual discharge.
        // Integrate consecutive negative-current samples as independent
        // evidence, without counting time asleep or unsampled intervals.
        if let current, current < -0.08,
           let previous = active.lastNativeCurrentAmps, previous < -0.08,
           let previousDate = active.lastCurrentSampleAt {
            let interval = now.timeIntervalSince(previousDate)
            if (0..<45).contains(interval) {
                let milliampHours = -(previous + current) / 2 * interval / 3.6
                active.integratedDischargeMAh = (active.integratedDischargeMAh ?? 0) + milliampHours
            }
        }
        active.lastNativeCurrentAmps = current
        active.lastCurrentSampleAt = current == nil ? nil : now
        let integratedPercent: Double
        let currentProgress: Bool
        if let full = active.startingFullMAh, full > 0 {
            let accumulated = active.integratedDischargeMAh ?? 0
            integratedPercent = accumulated / full * 100
            currentProgress = (accumulated - (active.integratedProgressMAh ?? 0)) / full * 100 >= 0.25
        } else {
            integratedPercent = 0
            currentProgress = false
        }
        let displayProgress = displayed < active.lastDisplay
        let consumed: Double
        let rawProgress: Bool
        if let capacity, let startingCurrent = active.startingCurrentMAh,
           let startingFull = active.startingFullMAh, startingFull > 0 {
            // Firmware can revise the full-capacity estimate during a single
            // discharge. Measure both usage and progress against a fixed scale.
            let progressCurrent = active.progressCurrentMAh ?? startingCurrent
            consumed = (startingCurrent - capacity.current) / startingFull * 100
            rawProgress = (progressCurrent - capacity.current) / startingFull * 100 >= 0.25
        } else {
            consumed = active.startingRaw - raw
            rawProgress = (active.progressRaw ?? active.startingRaw) - raw >= 0.25
        }
        if displayProgress {
            active.lastDisplay = displayed
            active.lastDisplayChange = now
        }
        if active.progressAt == nil || displayProgress || rawProgress || currentProgress {
            active.progressAt = now
            active.progressRaw = raw
            active.progressCurrentMAh = capacity?.current
            active.integratedProgressMAh = active.integratedDischargeMAh
        }
        // Native firmware may delay the start. Give it this window only
        // before negative current or independent progress is observed.
        if let requestTime = active.waitingForCurrentSince {
            let elapsed = now.timeIntervalSince(requestTime)
            let started = current.map { $0 < -0.08 } == true || displayProgress || rawProgress
            if elapsed < Self.nativeStartGrace && (started || current == nil) {
                if started { active.progressAt = now }
                active.waitingForCurrentSince = nil
            }
        }
        session = active
        let requestedDrop = Double(max(1, active.startingDisplay - target))
        let displayHasStalled = now.timeIntervalSince(active.lastDisplayChange) >= 120
        let measuredConsumption = max(consumed, integratedPercent)
        // A pack reading is a separate scale. When both its trend and measured
        // discharge are credible, stop conservatively before the fallback
        // capacity budget. Only the system gauge can complete the request.
        let packReachedTarget = displayHasStalled
            && active.startingPackPercentage.map { $0 > target } == true
            && pack.map { $0 <= target } == true
            && current.map { $0 < -0.08 } == true
            && measuredConsumption >= 0.5
        let exhaustedBudget = displayHasStalled && measuredConsumption >= requestedDrop
        let noProgress = if let requestTime = active.waitingForCurrentSince {
            now.timeIntervalSince(requestTime) >= Self.nativeStartGrace
        } else {
            now.timeIntervalSince(active.progressAt ?? now) >= 300
        }
        let reason: StopReason?
        if packReachedTarget { reason = .packReachedTarget }
        else if exhaustedBudget { reason = .capacityBudget }
        else { reason = noProgress ? .stalled : nil }
        guard let reason else { return false }
        blockedTarget = target
        stopReason = reason
        return true
    }
}
