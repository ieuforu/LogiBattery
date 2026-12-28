import Foundation

struct BatteryReading {
    let percentage: Int
    let state: ChargingState
    let details: BatteryDetails
}

/// One slot owns its deadline. A timer firing for another slot never makes this one due.
final class BatteryChannel {
    private(set) var device: MouseBatteryDevice?
    private(set) var nextPoll: Date?
    private(set) var failures = 0
    private(set) var revision = 0
    private var voltages: [Int] = []

    init(_ cached: MouseBatteryDevice? = nil) {
        device = cached
        // A restored sample must not start a charge cycle before the first reply.
        if cached?.isSleeping == false { device?.isStale = true }
    }

    func requestProbe() {
        revision &+= 1
        nextPoll = .distantPast
    }

    func shouldQuery(reason: String, at now: Date) -> Bool {
        if nextPoll == .distantPast { return true }
        switch reason {
        case "heartbeat": return nextPoll.map { $0 <= now } ?? false
        case "linkWake", "hardwareEvent": return false
        case "inputWake": return device?.isSleeping == true
        case "menuOpen": return device?.isSleeping != true
        default: return true
        }
    }

    func receive(_ reading: BatteryReading, for identity: MouseBatteryDevice, at now: Date) {
        revision &+= 1
        var d = identity
        d.percentage = reading.percentage
        d.chargingState = reading.state
        d.details = reading.details
        d.updatedAt = now
        d.isStale = false
        d.isSleeping = false
        d.estimatedHours = nil
        if let mv = reading.details.millivolts {
            // A single voltage spike should not trigger a low alert. Never average
            // across a power transition or smooth a real, hardware-reported SoC.
            if device?.id != d.id || device?.chargingState != d.chargingState ||
                now.timeIntervalSince(device?.updatedAt ?? now) > 1800 {
                voltages.removeAll()
            }
            voltages.append(mv)
            voltages = Array(voltages.suffix(3))
            let stable = voltages.sorted()[voltages.count / 2]
            d.percentage = reading.state == .full ? 100 : HIDPPController.voltageToPercentage(millivolts: stable)
        } else {
            voltages.removeAll()
        }
        device = d
        failures = 0
        nextPoll = now.addingTimeInterval(d.isActivelyCharging || d.hasChargingError || d.chargingState == .unknown ? 60 : 900)
    }

    func miss(wired: Bool, at now: Date) {
        failures = min(failures + 1, 4)
        device?.isStale = true
        if failures >= 4 && (!wired || device == nil) {
            sleep()
        } else {
            nextPoll = now.addingTimeInterval([2.0, 10, 30, 60][failures - 1])
        }
    }

    func sleep() {
        revision &+= 1
        nextPoll = nil
        voltages.removeAll()
        device?.isSleeping = true
        device?.isStale = false
        device?.estimatedHours = nil
    }

    /// Carry only a fresh percentage across transports. Never copy link state,
    /// charging flags, or polling deadlines from USB to the receiver.
    private static func synchronizePercentage(_ radio: inout MouseBatteryDevice, from wired: MouseBatteryDevice) {
        guard !radio.isWired, wired.isWired, !wired.isUnavailable,
              radio.powerKey == wired.powerKey, wired.updatedAt >= radio.updatedAt else { return }
        if !radio.isSleeping && wired.updatedAt > radio.updatedAt { radio.isStale = true }
        radio.percentage = wired.percentage
        radio.updatedAt = wired.updatedAt
        radio.estimatedHours = nil
        if let source = wired.details?.source {
            if radio.details == nil { radio.details = BatteryDetails(source: source) }
            radio.details?.source = source
        }
    }

    static func synchronizeCache(_ cached: inout [MouseBatteryDevice], from wired: MouseBatteryDevice) {
        guard wired.isWired else { return }
        let matches = cached.indices.filter { !cached[$0].isWired && cached[$0].powerKey == wired.powerKey }
        if matches.count == 1 {
            synchronizePercentage(&cached[matches[0]], from: wired)
        }
    }

    static func visibleDevices(_ channels: [BatteryChannel]) -> [MouseBatteryDevice] {
        let groups = Dictionary(grouping: channels.filter { $0.device != nil }) { $0.device!.powerKey }
        var result: [MouseBatteryDevice] = []
        for group in groups.values {
            if group.count == 2, let usb = group.first(where: { $0.device?.isWired == true })?.device,
               let radio = group.first(where: { $0.device?.isWired == false }) {
                if var rf = radio.device {
                    synchronizePercentage(&rf, from: usb)
                    radio.device = rf
                }
                if usb.isStale, let rf = radio.device, !rf.isUnavailable {
                    result.append(rf)
                } else {
                    result.append(usb)
                }
            } else {
                for channel in group {
                    guard var d = channel.device else { continue }
                    if group.count > 1 { d.identitySuffix = "#"+d.id }
                    result.append(d)
                }
            }
        }
        return result.sorted {
            if $0.isUnavailable != $1.isUnavailable { return !$0.isUnavailable }
            if $0.name == $1.name { return $0.id < $1.id }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}

struct BatteryAlerts {
    enum Kind: Equatable { case low, full, error }
    private enum Cycle { case charging, completed }
    private var cycles: [String: Cycle] = [:]
    private var wired: Set<String> = []
    private var errors: Set<String> = []
    private var low: Set<String> = []

    mutating func resetLow() { low.removeAll() }

    mutating func evaluate(_ devices: [MouseBatteryDevice], threshold: Int, notifyFull: Bool)
        -> [(MouseBatteryDevice, Kind)] {
        let present = Set(devices.map(\.powerKey))
        cycles = cycles.filter { present.contains($0.key) }
        errors.formIntersection(present)
        low.formIntersection(present)
        var alerts: [(MouseBatteryDevice, Kind)] = []
        for d in devices {
            let key = d.powerKey
            if wired.contains(key) && !d.isWired {
                cycles[key] = nil
                errors.remove(key)
            }
            guard !d.isUnavailable else { continue }
            if d.hasChargingError {
                if errors.insert(key).inserted { alerts.append((d, .error)) }
                cycles[key] = nil
                continue
            }
            guard d.chargingState != .unknown else { continue }
            errors.remove(key)
            if d.isActivelyCharging {
                if cycles[key] == nil { cycles[key] = .charging }
            } else if d.chargingState == .full {
                if cycles[key] == .charging && notifyFull { alerts.append((d, .full)) }
                cycles[key] = .completed
            } else if d.isOnBattery {
                cycles[key] = nil
            }
            if !d.isOnBattery || d.percentage > threshold + 5 {
                low.remove(key)
            } else if threshold > 0 && d.percentage <= threshold && low.insert(key).inserted {
                alerts.append((d, .low))
            }
        }
        wired = Set(devices.filter(\.isWired).map(\.powerKey))
        return alerts
    }
}

/// Persist only aggregate discharge rates in the local app preferences.
/// Session anchors stay in memory so a restart or sleep cannot count as use.
final class RuntimeEstimator {
    private struct History: Codable {
        var seconds: TimeInterval = 0
        var drop: Double = 0
    }
    private struct Anchor {
        let start: Date
        let level: Int
        var last: Date
    }
    private static let storageKey = "wirelessRuntimeHistory.v1"
    private let defaults: UserDefaults
    private var histories: [String: History]
    private var anchors: [String: Anchor] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        histories = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([String: History].self, from: $0) } ?? [:]
    }

    func interrupt() { anchors.removeAll() }

    func update(_ devices: inout [MouseBatteryDevice]) {
        let present = Set(devices.map(\.powerKey))
        anchors = anchors.filter { present.contains($0.key) }
        for i in devices.indices {
            let d = devices[i]
            let key = d.powerKey
            devices[i].estimatedHours = nil
            guard d.isOnBattery, d.details?.source == .percentage else {
                anchors[key] = nil
                continue
            }
            var history = histories[key] ?? History()
            let now = d.updatedAt
            if var anchor = anchors[key], now >= anchor.last, now.timeIntervalSince(anchor.last) <= 1_200,
               d.percentage <= anchor.level {
                let seconds = now.timeIntervalSince(anchor.start)
                let drop = Double(anchor.level - d.percentage)
                if drop == 0 {
                    anchor.last = now
                    anchors[key] = anchor
                } else {
                    // Ignore an abrupt recalibration and bound the influence of old usage.
                    if seconds >= 60 * drop && seconds <= 86_400 {
                        let weight = min(1, 100 / max(1, history.drop))
                        history.seconds = history.seconds * weight + seconds
                        history.drop = history.drop * weight + drop
                        histories[key] = history
                        if let data = try? JSONEncoder().encode(histories) {
                            defaults.set(data, forKey: Self.storageKey)
                        }
                    }
                    anchors[key] = nil
                }
            } else {
                anchors[key] = nil
            }
            if anchors[key] == nil { anchors[key] = Anchor(start: now, level: d.percentage, last: now) }
            if history.seconds >= 7200, history.drop >= 5, d.percentage > 0 {
                let hours = Double(d.percentage) * history.seconds / history.drop / 3600
                if hours.isFinite && hours >= 0 && hours < 2400 {
                    devices[i].estimatedHours = hours < 1 ? 0 : Int(hours.rounded())
                }
            }
        }
    }
}
