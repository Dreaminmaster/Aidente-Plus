import Foundation

/// Progress is observed capacity loss, never a fabricated replacement for the
/// macOS percentage or a new coordinate for hardware charge control.
public struct DischargeProgress: Equatable {
    private struct DisplayBaseline: Equatable {
        let percentage: Int
        let capacity: Int
        let fullCapacity: Int
        let date: Date
    }

    private var target: Int?
    private var baseline: Int?
    private var lastDate: Date?
    public private(set) var consumedMilliampHours: Int?
    private var displayBaseline: DisplayBaseline?
    public private(set) var watts: Double?
    public private(set) var laggingSystemPercentage: Int?
    public init() {}
    public mutating func update(requested: Bool, target: Int, capacity: Int?,
                                batteryPower: Double, date: Date?, now: Date,
                                displayedPercentage: Int? = nil, fullCapacity: Int? = nil) {
        guard requested else { self = Self(); return }
        if self.target != target { self = Self(); self.target = target }
        guard let date, now.timeIntervalSince(date) >= -1,
              now.timeIntervalSince(date) < 15,
              batteryPower.isFinite else {
            watts = nil
            laggingSystemPercentage = nil
            return
        }
        updateDisplayLag(percentage: displayedPercentage, capacity: capacity,
                         fullCapacity: fullCapacity, power: batteryPower, date: date)
        guard date != lastDate else { return }
        lastDate = date
        watts = batteryPower
        guard let capacity, capacity >= 0 else {
            consumedMilliampHours = nil
            return
        }
        if baseline == nil { baseline = capacity }
        // A recharge or capacity-model correction must not inflate discharge
        // progress. A later session starts a new baseline.
        consumedMilliampHours = max(0, (baseline ?? capacity) - capacity)
    }

    private mutating func updateDisplayLag(percentage: Int?, capacity: Int?, fullCapacity: Int?,
                                           power: Double, date: Date) {
        laggingSystemPercentage = nil
        guard let percentage, (0...100).contains(percentage),
              let capacity, capacity >= 0, let fullCapacity, fullCapacity > 0 else { return }
        guard let baseline = displayBaseline, baseline.percentage == percentage else {
            displayBaseline = DisplayBaseline(percentage: percentage, capacity: capacity,
                                              fullCapacity: fullCapacity, date: date)
            return
        }
        // The beginning of this displayed level provides a fixed reference even
        // when firmware revises the full-charge capacity estimate.
        let lostCapacity = Double(baseline.capacity - capacity)
        if power < -1, date.timeIntervalSince(baseline.date) >= 120,
           lostCapacity >= Double(baseline.fullCapacity) / 100 {
            laggingSystemPercentage = percentage
        }
    }
}

public enum ChargeTrackMotion: Equatable {
    case stopped, charging, discharging
    public static func observed(isCharging: Bool, batteryPower: Double, fresh: Bool) -> Self {
        switch ObservedBatteryFlow.resolve(reportsCharging: isCharging, watts: batteryPower, fresh: fresh) {
        case .charging: return .charging
        case .discharging: return .discharging
        case .held, .unconfirmed: return .stopped
        }
    }
}

public enum ObservedBatteryFlow: Equatable {
    case unconfirmed, held, charging, discharging

    public static func resolve(reportsCharging: Bool, watts: Double, fresh: Bool) -> Self {
        guard fresh, watts.isFinite else { return .unconfirmed }
        if watts > 1 { return .charging }
        if watts < -1, !reportsCharging { return .discharging }
        return reportsCharging ? .unconfirmed : .held
    }
}
