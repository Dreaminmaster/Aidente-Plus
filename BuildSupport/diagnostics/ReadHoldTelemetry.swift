import Foundation
import IOKit
import smc_power

let voltage = try SMCBattery.getVoltage()
let current = try SMCBattery.getCurrent()
let adapterVoltage = try? SMCAdapter.getVoltage()
let adapterCurrent = try? SMCAdapter.getCurrent()
let raw = try? SMCBattery.rawCapacity()
let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
let registry = SystemBatteryReading.registrySnapshot(service: service)
let pack = SystemBatteryReading.packData(service: service)
if service != 0 { IOObjectRelease(service) }

var output: [String: Any] = [
    "timestamp": ISO8601DateFormatter().string(from: Date()),
    "displayPercent": try SMCBattery.macOSPercentage(),
    "externalConnected": try SMCBattery.externalPowerConnected(),
    "batteryW": voltage * current,
    "batteryA": current,
]
if let raw, raw.full > 0 {
    output["rawPercent"] = raw.current / raw.full * 100
    output["rawCurrentMAh"] = raw.current
    output["rawFullMAh"] = raw.full
}
if let adapterVoltage, let adapterCurrent { output["adapterW"] = adapterVoltage * adapterCurrent }
if let current = registry?["CurrentCapacity"] as? Int,
   let maximum = registry?["MaxCapacity"] as? Int, maximum > 0, (0...maximum).contains(current) {
    output["registryPercent"] = Int((Double(current) / Double(maximum) * 100).rounded())
}
if let gauge = pack?["StateOfCharge"] as? Int, (0...100).contains(gauge) {
    output["packStateOfCharge"] = gauge
}
if let fullyCharged = registry?["FullyCharged"] as? Bool {
    output["systemReportsFullyCharged"] = fullyCharged
}
if let charging = registry?["IsCharging"] as? Bool { output["systemReportsCharging"] = charging }
if let temperature = try? SMCBattery.temperatureCelsius() { output["temperatureC"] = temperature }
if let forcedDischarge = try? SMCBattery.probe().getForceDischarging() { output["forcedDischargeRegister"] = forcedDischarge }
if let led = try? SMCAdapter.probe().getMagSafeLEDState() { output["ledRegister"] = led.rawValue }
if let limit = try? NativeChargeLimit().read() {
    output["nativeLimit"] = limit.limit
    output["nativeLimitEnabled"] = limit.enabled
}
if let registrations = NativeChargeRegistration.read() {
    output["activeNativeLimits"] = registrations.map(\.percentage)
}
print(String(decoding: try JSONSerialization.data(withJSONObject: output, options: .sortedKeys), as: UTF8.self))
