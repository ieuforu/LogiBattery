import Foundation

private var checks = 0
private func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    guard condition() else { fatalError("Line \(line): \(message)") }
    checks += 1
}

let t = Date(timeIntervalSinceReferenceDate: 10_000)
func at(_ seconds: Int) -> Date { t.addingTimeInterval(TimeInterval(seconds)) }
func mouse(_ wired: Bool, _ soc: Int, _ state: ChargingState, _ seconds: Int = 0) -> MouseBatteryDevice {
    var device = MouseBatteryDevice(id: wired ? "usb" : "rf", name: "PRO X SUPERLIGHT 2 SE",
        percentage: soc, chargingState: state, isWired: wired, isSleeping: false,
        productId: wired ? 0xC09B : 0xC547, slot: wired ? 255 : 1, updatedAt: at(seconds))
    device.details = BatteryDetails(source: .percentage)
    return device
}
func unified(_ payload: [UInt8], version: UInt8 = 5, soc: Bool = true) -> BatteryReading? {
    HIDPPController.decodeBatteryBroadcast(featureId: 0x1004, bytes: [0x11,255,6,0] + payload,
                                           supportsSoC: soc, version: version)
}
func voltage(_ mv: Int, _ flags: UInt8) -> BatteryReading? {
    HIDPPController.decodeBatteryBroadcast(featureId: 0x1001,
        bytes: [17,1,4,0,UInt8(mv >> 8), UInt8(mv & 255),flags])
}

// Observed 0x1004 v5 status payload from 046d:c09b.
let full = unified([0x64,8,3,1,0,0])!
check(full.percentage == 100 && full.state == .full, "SE full")
check(full.details == BatteryDetails(source: .percentage, featureVersion: 5, statusCode: 3,
      externalPower: 1, fastCharging: 0, removableBattery: 0), "extended fields")
let states: [ChargingState] = [.discharging,.recharging,.slowRecharge,.full,.error,.recharging,.unknown,.unknown]
for (code, state) in states.enumerated() {
    check(unified([50,4,UInt8(code) | 0xF8])?.state == state, "0x1004 status \(code)")
}
check(unified([80,4,1,9,3,3], version: 3)?.details.fastCharging == nil, "v3 padding")
check(unified([80,4,1,9,3,3], version: 4)?.details.removableBattery == nil, "v4 padding")
check(unified([80,4,1,9,3,3])?.details.fastCharging == 1, "fast charging mask")
check(unified([80,4,1])?.details.externalPower == nil, "short packet")
check(unified([80,4]) == nil && unified([255,0,0]) == nil, "reject invalid payload")
check(unified([0,1,0])?.percentage == 0, "reported zero")
check(unified([0,4,0], soc: false)?.percentage == 50, "level estimate")
check(unified([0,0,0], soc: false) == nil, "no invented zero")
check(HIDPPController.parseLegacyChargingStatus(2) == .almostFull, "legacy almost full")
check(HIDPPController.parseLegacyChargingStatus(4) == .slowRecharge, "legacy slow")
check(voltage(4067, 0x81)?.state == .full && voltage(4067, 0x82)?.state == .error, "voltage state")
check(voltage(4067, 0x90)?.state == .slowRecharge && voltage(4067, 0x88)?.state == .recharging, "voltage modes")
check(voltage(0,0) == nil, "invalid voltage")
let wireless = mouse(false, 14, .discharging)
let wired = mouse(true, 82, .recharging, 1)
let charged = mouse(true, 100, .full, 2)
let v = BatteryChannel()
for (i,mv) in [4067,4067,3500].enumerated() {
    v.receive(voltage(mv,0)!, for: wireless, at: at(i))
}
check(v.device?.percentageText == "≈90%", "reject isolated voltage dip")
v.receive(voltage(3811,0x80)!, for: wireless, at: at(4))
check(v.device?.percentage == 50, "clear filter across power change")

let rf = BatteryChannel()
let usb = BatteryChannel()
rf.receive(unified([14,2,0])!, for: wireless, at: t)
usb.receive(unified([82,4,5,1,1])!, for: wired, at: at(1))
check(usb.device?.statusDescription == "有线 · 快速充电", "fast label")
check(usb.shouldQuery(reason: "heartbeat", at: at(61)), "charging deadline")
check(!rf.shouldQuery(reason: "heartbeat", at: at(61)), "independent radio deadline")
check(rf.shouldQuery(reason: "heartbeat", at: at(900)), "radio fallback")
rf.sleep()
check(!rf.shouldQuery(reason: "menuOpen", at: at(2000)) && rf.nextPoll == nil, "no sleep poll")
check(BatteryChannel.visibleDevices([rf,usb]).count == 1 && rf.device?.percentage == 82, "USB sync")
usb.receive(full, for: wired, at: at(2))
check(usb.nextPoll == at(902), "full uses long interval")
check(BatteryChannel.visibleDevices([usb,rf]).first?.isWired == true, "prefer USB")
let unplugged = BatteryChannel.visibleDevices([rf]).first!
check(unplugged.percentage == 100 && unplugged.isSleeping && unplugged.chargingState == .discharging, "no rollback or USB flags")
var cache = [wireless]
BatteryChannel.synchronizeCache(&cache, from: charged)
BatteryChannel.synchronizeCache(&cache, from: wired)
check(cache[0].percentage == 100 && cache[0].updatedAt == at(2), "re-enumeration cache")
var second = wireless
second.id = "second"
let pair = BatteryChannel.visibleDevices([rf, BatteryChannel(second)])
check(Set(pair.map(\.powerKey)).count == 2, "identical radio names")
rf.requestProbe()
check(rf.shouldQuery(reason: "linkWake", at: t) && !usb.shouldQuery(reason: "linkWake", at: t), "targeted wake")
rf.receive(unified([99,8,0])!, for: wireless, at: at(3))
for (i,delay) in [2,10,30].enumerated() {
    rf.miss(wired: false, at: at(10+i))
    check(rf.nextPoll == at(10+i+delay) && rf.device?.statusDescription == "无线 · 等待响应", "retry \(i)")
}
rf.miss(wired: false, at: at(60))
check(rf.device?.isSleeping == true && rf.nextPoll == nil, "repeated RF failure")
rf.receive(unified([99,8,0])!, for: wireless, at: at(61))
check(rf.failures == 0 && rf.device?.isOnBattery == true, "recover RF")
for _ in 1...4 { usb.miss(wired: true, at: at(62)) }
check(usb.nextPoll == at(122) && usb.device?.isSleeping == false, "wired timeout")
check(BatteryChannel.visibleDevices([usb,rf]).first?.id == "rf", "prefer live radio over stale USB")

var alerts = BatteryAlerts()
func events(_ devices: MouseBatteryDevice...) -> [BatteryAlerts.Kind] {
    alerts.evaluate(devices, threshold: 15, notifyFull: true).map(\.1)
}
check(events(charged).isEmpty, "startup full")
check(events(wireless) == [.low] && events(wireless).isEmpty, "low once")
check(events(wired).isEmpty && events(mouse(true,100,.unknown)).isEmpty, "no guessed full")
check(events(charged) == [.full] && events(charged).isEmpty, "full once")
check(events(wired).isEmpty && events(charged).isEmpty, "no top-off duplicate")
check(events().isEmpty && events(mouse(true,96,.recharging)).isEmpty && events(charged) == [.full], "rapid replug")
check(events(unplugged).isEmpty && events(wired).isEmpty && events(charged) == [.full], "sleep during switch")
let error = mouse(true, 3, .error)
check(events(error) == [.error] && events(error).isEmpty && events(charged).isEmpty, "error once")
check(events(mouse(true, 3, .discharging)).isEmpty, "no wired low alert")
var external = mouse(false, 3, .discharging)
external.details?.externalPower = 1
check(events(external).isEmpty, "external power")
external.details?.removableBattery = 1
check(!external.isUnavailable && external.percentageText == "3%", "unverified flag cannot hide battery")
check(BatteryChannel(wired).device?.isStale == true, "restored sample is not a new event")
var priorRF = [wireless]
BatteryChannel.synchronizeCache(&priorRF, from: charged)
check(priorRF[0].isStale && priorRF[0].percentage == 100 && !priorRF[0].isOnBattery, "await genuine RF sample")
var multiCache = [wireless, second]
BatteryChannel.synchronizeCache(&multiCache, from: charged)
check(multiCache == [wireless,second], "ambiguous receiver identities")
var muted = BatteryAlerts()
_ = muted.evaluate([wired], threshold: 0, notifyFull: false)
check(muted.evaluate([charged,second], threshold: 0, notifyFull: false).isEmpty, "disabled reminders")

let suite = "LogiBattery.test.\(UUID().uuidString)"
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
let estimator = RuntimeEstimator(defaults: defaults)
func observe(_ device: MouseBatteryDevice, using model: RuntimeEstimator = estimator) -> Int? {
    var devices = [device]
    model.update(&devices)
    return devices[0].estimatedHours
}
for i in 0...7 {
    check(observe(mouse(false,100-i,.discharging,i*900)) == nil, "insufficient history")
}
check(observe(mouse(false,92,.discharging,7200)) == 23, "learned rate")
check(observe(wired) == nil && observe(unplugged) == nil && observe(error) == nil, "invalid periods")
check(observe(mouse(false,80,.discharging,14400)) == 20, "exclude plugged time")
estimator.interrupt()
check(observe(mouse(false,60,.discharging,15300)) == 15, "exclude system sleep")
check(observe(mouse(false,40,.discharging,20000)) == 10, "exclude long gap")
check(observe(mouse(false,20,.discharging,20100)) == 5, "exclude sudden drop")
check(observe(mouse(false,80,.discharging), using: RuntimeEstimator(defaults: defaults)) == 20, "persist aggregates")
let legacy = #"{"id":"rf","name":"mouse","percentage":10,"chargingState":"discharging","isWired":false,"isSleeping":false,"productId":1,"slot":1,"updatedAt":42}"#
let restored = try JSONDecoder().decode(MouseBatteryDevice.self, from: Data(legacy.utf8))
check(!restored.isStale && restored.details == nil && restored.percentageText == "10%", "old cache")
print("Passed \(checks) power-management checks")
