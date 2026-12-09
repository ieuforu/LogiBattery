import Foundation
import IOKit
import IOKit.hid

/// Describes a discovered HID++ 2.0 battery feature on a specific device/slot so
/// incoming unsolicited hardware broadcasts can be decoded directly without re-polling.
public struct BatteryFeatureDescriptor: Equatable, Sendable {
    public let productId: Int
    public let slot: UInt8
    public let featureId: UInt16
    public let featureIndex: UInt8
}

/// Hardware push events emitted by `LogitechHardwareWatcher` (USB/HID++ SSE stream).
public enum HardwareStreamEvent: Sendable {
    /// USB device attached or removed (e.g., USB-C charging cable or receiver plugged/unplugged).
    case topologyChanged
    /// Receiver pushed HID++ 1.0 `0x41` wireless link-state transition (sleep / wake).
    case wirelessLinkChanged(productId: Int, slot: UInt8, isConnected: Bool)
    /// Device pushed an unsolicited HID++ 2.0 battery broadcast (`swId == 0`) — zero extra poll needed.
    case batteryBroadcast(productId: Int, slot: UInt8, percentage: Int, chargingState: ChargingState)
    /// Unrecognized unsolicited HID++ broadcast that may indicate state change.
    case unsolicitedActivity
}

/// Pure Swift IOKit HID++ 2.0 reader for Logitech wireless receivers (Lightspeed/Bolt/Unifying)
/// and wired Logitech HID++ devices. Accesses Vendor UsagePage 0xFF00 so macOS Input Monitoring is not required.
public final class HIDPPBatteryReader {
    static let logitechVendorID = 0x046D
    static let vendorUsagePage = 0xFF00
    static let lightspeedReceiverPIDs: Set<Int> = [
        0xC539, 0xC53F, 0xC541, 0xC545, 0xC547, 0xC54D
    ]
    static let multiSlotReceiverPIDs: Set<Int> = [
        0xC52B, 0xC52F, 0xC532, 0xC534, // Unifying / Nano
        0xC548 // Logi Bolt
    ]

    // HID++ 2.0 Feature IDs
    static let featureDeviceNameType: UInt16 = 0x0005
    static let featureBatteryStatus: UInt16 = 0x1000
    static let featureBatteryVoltage: UInt16 = 0x1001
    static let featureUnifiedBattery: UInt16 = 0x1004

    public struct PollResult {
        public let devices: [MouseBatteryDevice]
        public let receiverConnected: Bool
        public let featureDescriptors: [BatteryFeatureDescriptor]
    }

    static func isReceiverPID(_ pid: Int) -> Bool {
        lightspeedReceiverPIDs.contains(pid) || multiSlotReceiverPIDs.contains(pid)
    }

    /// Performs a synchronous, fast (~40-60ms) HID++ 2.0 query of all connected Logitech devices.
    /// Also ensures Wireless Notifications (HID++ 1.0 register 0x00, p1 bit 0) is enabled on receivers.
    public static func pollAllDevices(previousDevices: [MouseBatteryDevice] = []) -> PollResult {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDVendorIDKey as String: logitechVendorID,
            kIOHIDDeviceUsagePageKey as String: vendorUsagePage
        ]
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
        let openMgr = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openMgr == kIOReturnSuccess else {
            return PollResult(devices: [], receiverConnected: false, featureDescriptors: [])
        }
        defer {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }

        guard let hidDevices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !hidDevices.isEmpty else {
            return PollResult(devices: [], receiverConnected: false, featureDescriptors: [])
        }

        var foundDevices: [MouseBatteryDevice] = []
        var descriptors: [BatteryFeatureDescriptor] = []
        var anyReceiverOrDevice = false

        for hidDevice in hidDevices {
            let pid = (IOHIDDeviceGetProperty(hidDevice, kIOHIDProductIDKey as CFString) as? Int) ?? 0
            let maxOut = (IOHIDDeviceGetProperty(hidDevice, kIOHIDMaxOutputReportSizeKey as CFString) as? Int) ?? 0
            // HID++ long report requires 20-byte output report
            guard maxOut >= 20 else { continue }
            anyReceiverOrDevice = true

            let isLightspeed = lightspeedReceiverPIDs.contains(pid)
            let isMultiSlot = multiSlotReceiverPIDs.contains(pid)
            let session = DeviceSession(device: hidDevice)
            guard session.open() else { continue }
            defer { session.close() }

            if isLightspeed || isMultiSlot {
                // Ensure the receiver forwards wireless link & battery notifications to the host (read-modify-write)
                session.ensureWirelessNotificationsEnabled()
            }

            if isLightspeed {
                if let (dev, desc) = queryDevice(session: session, pid: pid, slot: 1, isWired: false) {
                    foundDevices.append(dev)
                    descriptors.append(desc)
                }
            } else if isMultiSlot {
                for slot: UInt8 in 1...6 {
                    if let (dev, desc) = queryDevice(session: session, pid: pid, slot: slot, isWired: false) {
                        foundDevices.append(dev)
                        descriptors.append(desc)
                    }
                }
            } else {
                // Direct USB wired Logitech device (e.g. PRO X SUPERLIGHT 2 SE plugged in via USB-C: 0xC09B)
                if let (dev, desc) = queryDevice(session: session, pid: pid, slot: 0xFF, isWired: true) {
                    foundDevices.append(dev)
                    descriptors.append(desc)
                }
            }
        }

        // Deduplicate if the same mouse is both wired (USB-C charging) and paired to receiver
        var deduped: [MouseBatteryDevice] = []
        for dev in foundDevices {
            if let existingIdx = deduped.firstIndex(where: { $0.name.caseInsensitiveCompare(dev.name) == .orderedSame }) {
                if dev.isWired || dev.chargingState.isCharging {
                    deduped[existingIdx] = dev
                }
            } else {
                deduped.append(dev)
            }
        }

        // If receiver is connected but mouse is currently asleep (didn't answer radio query),
        // preserve previous cached devices marked as sleeping so UI stays informative.
        if deduped.isEmpty && anyReceiverOrDevice && !previousDevices.isEmpty {
            let sleepingDevices = previousDevices.map { prev in
                MouseBatteryDevice(
                    id: prev.id,
                    name: prev.name,
                    percentage: prev.percentage,
                    chargingState: .discharging,
                    isWired: false,
                    isSleeping: true,
                    productId: prev.productId,
                    slot: prev.slot,
                    updatedAt: prev.updatedAt
                )
            }
            return PollResult(devices: sleepingDevices, receiverConnected: true, featureDescriptors: descriptors)
        }

        return PollResult(devices: deduped, receiverConnected: anyReceiverOrDevice, featureDescriptors: descriptors)
    }

    private static func queryDevice(
        session: DeviceSession,
        pid: Int,
        slot: UInt8,
        isWired: Bool
    ) -> (MouseBatteryDevice, BatteryFeatureDescriptor)? {
        // 1. Try Unified Battery (0x1004) first (PRO X SUPERLIGHT 2 SE & modern Logitech devices)
        if let feat = session.getFeatureIndex(devIdx: slot, featureId: featureUnifiedBattery),
           let resp = session.request(devIdx: slot, featureIdx: feat, function: 0x01),
           resp.count >= 7, resp[2] != 0xFF, resp[2] != 0x8F {
            let soc = Int(resp[4])
            let charging = parseUnifiedChargingStatus(resp[6])
            let name = session.getDeviceName(devIdx: slot) ?? "Logitech 鼠标"
            let device = MouseBatteryDevice(
                id: "\(pid)-\(slot)-\(name)",
                name: name,
                percentage: soc,
                chargingState: charging,
                isWired: isWired,
                isSleeping: false,
                productId: pid,
                slot: slot,
                updatedAt: Date()
            )
            let desc = BatteryFeatureDescriptor(productId: pid, slot: slot, featureId: featureUnifiedBattery, featureIndex: feat)
            return (device, desc)
        }

        // 2. Fallback: Battery Status (0x1000)
        if let feat = session.getFeatureIndex(devIdx: slot, featureId: featureBatteryStatus),
           let resp = session.request(devIdx: slot, featureIdx: feat, function: 0x00),
           resp.count >= 7, resp[2] != 0xFF, resp[2] != 0x8F {
            let soc = Int(resp[4])
            let charging = parseLegacyChargingStatus(resp[6])
            let name = session.getDeviceName(devIdx: slot) ?? "Logitech 鼠标"
            let device = MouseBatteryDevice(
                id: "\(pid)-\(slot)-\(name)",
                name: name,
                percentage: soc,
                chargingState: charging,
                isWired: isWired,
                isSleeping: false,
                productId: pid,
                slot: slot,
                updatedAt: Date()
            )
            let desc = BatteryFeatureDescriptor(productId: pid, slot: slot, featureId: featureBatteryStatus, featureIndex: feat)
            return (device, desc)
        }

        // 3. Fallback: Battery Voltage (0x1001)
        if let feat = session.getFeatureIndex(devIdx: slot, featureId: featureBatteryVoltage),
           let resp = session.request(devIdx: slot, featureIdx: feat, function: 0x00),
           resp.count >= 7, resp[2] != 0xFF, resp[2] != 0x8F {
            let mv = (Int(resp[4]) << 8) | Int(resp[5])
            let flags = resp[6]
            let soc = voltageToPercentage(millivolts: mv)
            let isCharging = (flags & 0x80) != 0
            let isFull = (flags & 0xC0) == 0xC0
            let charging: ChargingState = isFull ? .full : (isCharging ? .recharging : .discharging)
            let name = session.getDeviceName(devIdx: slot) ?? "Logitech 鼠标"
            let device = MouseBatteryDevice(
                id: "\(pid)-\(slot)-\(name)",
                name: name,
                percentage: soc,
                chargingState: charging,
                isWired: isWired,
                isSleeping: false,
                productId: pid,
                slot: slot,
                updatedAt: Date()
            )
            let desc = BatteryFeatureDescriptor(productId: pid, slot: slot, featureId: featureBatteryVoltage, featureIndex: feat)
            return (device, desc)
        }

        return nil
    }

    static func parseUnifiedChargingStatus(_ code: UInt8) -> ChargingState {
        switch code {
        case 0: return .discharging
        case 1: return .recharging
        case 2: return .almostFull
        case 3: return .full
        case 4: return .slowRecharge
        case 5, 6, 7: return .error
        default: return .unknown
        }
    }

    static func parseLegacyChargingStatus(_ code: UInt8) -> ChargingState {
        switch code {
        case 0: return .discharging
        case 1, 2: return .recharging
        case 3: return .full
        case 4: return .slowRecharge
        case 5, 6: return .error
        default: return .unknown
        }
    }

    /// Standard Li-Ion discharge curve approximation for legacy HID++ 0x1001 voltage-only mice
    static func voltageToPercentage(millivolts mv: Int) -> Int {
        let table: [(Int, Int)] = [
            (4186, 100), (4067, 90), (3989, 80), (3922, 70), (3859, 60),
            (3811, 50), (3778, 40), (3751, 30), (3717, 20), (3671, 10), (3500, 0)
        ]
        if mv >= table[0].0 { return 100 }
        if mv <= table.last!.0 { return 0 }
        for i in 0..<(table.count - 1) {
            let (vHi, pHi) = table[i]
            let (vLo, pLo) = table[i + 1]
            if mv >= vLo && mv <= vHi {
                let ratio = Double(mv - vLo) / Double(vHi - vLo)
                return pLo + Int((ratio * Double(pHi - pLo)).rounded())
            }
        }
        return 0
    }

    /// Decodes an unsolicited HID++ 2.0 battery broadcast payload (`bytes.count >= 7`, `eventIdx == 0`).
    static func decodeBatteryBroadcast(featureId: UInt16, bytes: [UInt8]) -> (Int, ChargingState)? {
        guard bytes.count >= 7 else { return nil }
        switch featureId {
        case featureUnifiedBattery:
            let soc = Int(bytes[4])
            guard soc <= 100 else { return nil }
            return (soc, parseUnifiedChargingStatus(bytes[6]))
        case featureBatteryStatus:
            let soc = Int(bytes[4])
            guard soc <= 100 else { return nil }
            return (soc, parseLegacyChargingStatus(bytes[6]))
        case featureBatteryVoltage:
            let mv = (Int(bytes[4]) << 8) | Int(bytes[5])
            guard mv >= 2500 && mv <= 5000 else { return nil }
            let flags = bytes[6]
            let isCharging = (flags & 0x80) != 0
            let isFull = (flags & 0xC0) == 0xC0
            let charging: ChargingState = isFull ? .full : (isCharging ? .recharging : .discharging)
            return (voltageToPercentage(millivolts: mv), charging)
        default:
            return nil
        }
    }

    // MARK: - Low-level HID++ Session

    private final class DeviceSession {
        private let device: IOHIDDevice
        private var reportBuffer = [UInt8](repeating: 0, count: 64)
        private var pendingResponse: [UInt8]?
        private var expectedReportId: UInt8 = 0x11
        private var expectedDevIdx: UInt8 = 0
        private var expectedSubOrFeature: UInt8 = 0
        private var expectedAddressOrFuncSw: UInt8 = 0

        init(device: IOHIDDevice) {
            self.device = device
        }

        func open() -> Bool {
            let res = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            guard res == kIOReturnSuccess else { return false }
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            IOHIDDeviceRegisterInputReportCallback(
                device,
                &reportBuffer,
                reportBuffer.count,
                { context, _, _, _, _, report, reportLength in
                    guard let context = context, reportLength > 0 else { return }
                    let session = Unmanaged<DeviceSession>.fromOpaque(context).takeUnretainedValue()
                    let bytes = Array(UnsafeBufferPointer(start: report, count: reportLength))
                    session.handleReport(bytes)
                },
                ctx
            )
            IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            return true
        }

        func close() {
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }

        private func handleReport(_ bytes: [UInt8]) {
            guard bytes.count >= 7 else { return }
            let reportId = bytes[0]
            guard reportId == 0x10 || reportId == 0x11 else { return }
            guard bytes[1] == expectedDevIdx else { return }

            // Normal HID++ 1.0 or 2.0 reply
            if bytes[2] == expectedSubOrFeature && bytes[3] == expectedAddressOrFuncSw {
                pendingResponse = bytes
                CFRunLoopStop(CFRunLoopGetCurrent())
                return
            }
            // HID++ 2.0 error (0xFF)
            if bytes[2] == 0xFF && bytes[3] == expectedSubOrFeature && bytes[4] == expectedAddressOrFuncSw {
                pendingResponse = bytes
                CFRunLoopStop(CFRunLoopGetCurrent())
                return
            }
            // HID++ 1.0 error (0x8F)
            if bytes[2] == 0x8F && bytes[3] == expectedSubOrFeature && bytes[4] == expectedAddressOrFuncSw {
                pendingResponse = bytes
                CFRunLoopStop(CFRunLoopGetCurrent())
                return
            }
        }

        /// Ensures HID++ 1.0 receiver register 0x00 (Enable Notifications) has Wireless Notifications bit (`p1 & 0x01`) set.
        /// Uses safe read-modify-write and skips writing if already enabled.
        func ensureWirelessNotificationsEnabled() {
            guard let cur = requestShort(devIdx: 0xFF, subId: 0x81, address: 0x00, params: [0, 0, 0], timeout: 0.15),
                  cur.count >= 7, cur[2] == 0x81, cur[3] == 0x00 else {
                return
            }
            let p0 = cur[4]
            let p1 = cur[5]
            let p2 = cur[6]
            if (p1 & 0x01) != 0 {
                return // Already enabled
            }
            _ = requestShort(devIdx: 0xFF, subId: 0x80, address: 0x00, params: [p0, p1 | 0x01, p2], timeout: 0.15)
        }

        private func requestShort(devIdx: UInt8, subId: UInt8, address: UInt8, params: [UInt8], timeout: Double) -> [UInt8]? {
            var packet = [UInt8](repeating: 0, count: 7)
            packet[0] = 0x10 // Short HID++ 1.0 report
            packet[1] = devIdx
            packet[2] = subId
            packet[3] = address
            for (i, b) in params.prefix(3).enumerated() {
                packet[4 + i] = b
            }

            pendingResponse = nil
            expectedReportId = 0x10
            expectedDevIdx = devIdx
            expectedSubOrFeature = subId
            expectedAddressOrFuncSw = address

            let res = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(0x10), packet, packet.count)
            guard res == kIOReturnSuccess else { return nil }

            let deadline = Date().addingTimeInterval(timeout)
            while pendingResponse == nil && Date() < deadline {
                CFRunLoopRunInMode(.defaultMode, 0.03, true)
            }
            return pendingResponse
        }

        func request(devIdx: UInt8, featureIdx: UInt8, function: UInt8, params: [UInt8] = [], timeout: Double = 0.20) -> [UInt8]? {
            let swId: UInt8 = 0x0A
            let funcSw = (function << 4) | swId
            var packet = [UInt8](repeating: 0, count: 20)
            packet[0] = 0x11 // Long HID++ 2.0 report
            packet[1] = devIdx
            packet[2] = featureIdx
            packet[3] = funcSw
            for (i, b) in params.prefix(16).enumerated() {
                packet[4 + i] = b
            }

            pendingResponse = nil
            expectedReportId = 0x11
            expectedDevIdx = devIdx
            expectedSubOrFeature = featureIdx
            expectedAddressOrFuncSw = funcSw

            let res = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(0x11), packet, packet.count)
            guard res == kIOReturnSuccess else { return nil }

            let deadline = Date().addingTimeInterval(timeout)
            while pendingResponse == nil && Date() < deadline {
                CFRunLoopRunInMode(.defaultMode, 0.03, true)
            }
            return pendingResponse
        }

        func getFeatureIndex(devIdx: UInt8, featureId: UInt16) -> UInt8? {
            let hi = UInt8((featureId >> 8) & 0xFF)
            let lo = UInt8(featureId & 0xFF)
            guard let resp = request(devIdx: devIdx, featureIdx: 0x00, function: 0x00, params: [hi, lo]),
                  resp.count >= 5,
                  resp[2] != 0xFF,
                  resp[2] != 0x8F,
                  resp[4] != 0x00 else {
                return nil
            }
            return resp[4]
        }

        func getDeviceName(devIdx: UInt8) -> String? {
            guard let feat = getFeatureIndex(devIdx: devIdx, featureId: HIDPPBatteryReader.featureDeviceNameType),
                  let lenResp = request(devIdx: devIdx, featureIdx: feat, function: 0x00),
                  lenResp.count >= 5, lenResp[2] != 0xFF, lenResp[2] != 0x8F else {
                return nil
            }
            let totalLen = Int(lenResp[4])
            guard totalLen > 0 && totalLen <= 64 else { return nil }
            var nameBytes: [UInt8] = []
            while nameBytes.count < totalLen {
                guard let chunk = request(devIdx: devIdx, featureIdx: feat, function: 0x01, params: [UInt8(nameBytes.count)]),
                      chunk.count >= 5, chunk[2] != 0xFF, chunk[2] != 0x8F else {
                    break
                }
                let remaining = totalLen - nameBytes.count
                let take = min(remaining, chunk.count - 4)
                nameBytes.append(contentsOf: chunk[4..<(4 + take)])
            }
            return String(bytes: nameBytes, encoding: .utf8)?
                .trimmingCharacters(in: CharacterSet.controlCharacters.union(.whitespacesAndNewlines))
        }
    }
}

/// Hardware SSE-style event-stream adapter over IOKit HID++ (0% idle CPU).
/// Listens for USB topology changes, receiver 0x41 wireless sleep/wake frames,
/// and unsolicited HID++ 2.0 battery broadcasts (`swId == 0`) decoded directly with zero extra polling.
public final class LogitechHardwareWatcher {
    private struct ListenerContext {
        weak var watcher: LogitechHardwareWatcher?
        let productId: Int
        let buffer: UnsafeMutablePointer<UInt8>
    }

    private struct FeatureKey: Hashable {
        let productId: Int
        let slot: UInt8
    }

    private var manager: IOHIDManager?
    private let onEvent: (HardwareStreamEvent) -> Void
    private var topologyDebounceItem: DispatchWorkItem?
    private var activityDebounceItem: DispatchWorkItem?
    private var listeners: [IOHIDDevice: UnsafeMutablePointer<ListenerContext>] = [:]
    private var featureMap: [FeatureKey: (featureId: UInt16, featureIndex: UInt8)] = [:]
    private var suppressUntil: CFAbsoluteTime = 0
    private var lastActivityDispatchedAt: CFAbsoluteTime = 0

    public init(onEvent: @escaping (HardwareStreamEvent) -> Void) {
        self.onEvent = onEvent
    }

    /// Updates the known `(productId, slot) -> (featureId, featureIndex)` map so incoming
    /// unsolicited battery broadcast frames can be parsed directly with zero outgoing USB traffic.
    public func updateFeatureDescriptors(_ descriptors: [BatteryFeatureDescriptor]) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            for desc in descriptors {
                let key = FeatureKey(productId: desc.productId, slot: desc.slot)
                self.featureMap[key] = (desc.featureId, desc.featureIndex)
            }
        }
    }

    /// Briefly suppresses unsolicited activity callbacks while our own poll exchanges reports.
    public func suppressNotifications(for seconds: TimeInterval) {
        let target = CFAbsoluteTimeGetCurrent() + seconds
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if target > self.suppressUntil {
                self.suppressUntil = target
            }
        }
    }

    public func start() {
        stop()
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDVendorIDKey as String: HIDPPBatteryReader.logitechVendorID,
            kIOHIDDeviceUsagePageKey as String: HIDPPBatteryReader.vendorUsagePage
        ]
        IOHIDManagerSetDeviceMatching(mgr, matching as CFDictionary)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            let watcher = Unmanaged<LogitechHardwareWatcher>.fromOpaque(context).takeUnretainedValue()
            watcher.registerPassiveReportListener(for: device)
            watcher.scheduleTopologyEvent(delay: 0.7)
        }, ctx)

        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            let watcher = Unmanaged<LogitechHardwareWatcher>.fromOpaque(context).takeUnretainedValue()
            watcher.unregisterPassiveReportListener(for: device)
            watcher.scheduleTopologyEvent(delay: 0.4)
        }, ctx)

        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = mgr
    }

    public func stop() {
        topologyDebounceItem?.cancel()
        topologyDebounceItem = nil
        activityDebounceItem?.cancel()
        activityDebounceItem = nil
        for (_, ctxPtr) in listeners {
            ctxPtr.pointee.buffer.deallocate()
            ctxPtr.deinitialize(count: 1)
            ctxPtr.deallocate()
        }
        listeners.removeAll()
        if let mgr = manager {
            IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            manager = nil
        }
    }

    private func registerPassiveReportListener(for device: IOHIDDevice) {
        let maxOut = (IOHIDDeviceGetProperty(device, kIOHIDMaxOutputReportSizeKey as CFString) as? Int) ?? 0
        guard maxOut >= 20 else { return }
        guard listeners[device] == nil else { return }

        let pid = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int) ?? 0
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        buf.initialize(repeating: 0, count: 64)

        let ctxPtr = UnsafeMutablePointer<ListenerContext>.allocate(capacity: 1)
        ctxPtr.initialize(to: ListenerContext(watcher: self, productId: pid, buffer: buf))
        listeners[device] = ctxPtr

        IOHIDDeviceRegisterInputReportCallback(device, buf, 64, { context, _, _, _, _, report, len in
            guard let context = context, len >= 7 else { return }
            let listenerCtx = context.assumingMemoryBound(to: ListenerContext.self).pointee
            guard let watcher = listenerCtx.watcher else { return }
            let bytes = Array(UnsafeBufferPointer(start: report, count: len))
            watcher.handleIncomingReport(productId: listenerCtx.productId, bytes: bytes)
        }, ctxPtr)
    }

    private func unregisterPassiveReportListener(for device: IOHIDDevice) {
        if let ctxPtr = listeners.removeValue(forKey: device) {
            ctxPtr.pointee.buffer.deallocate()
            ctxPtr.deinitialize(count: 1)
            ctxPtr.deallocate()
        }
    }

    private func handleIncomingReport(productId: Int, bytes: [UInt8]) {
        guard bytes.count >= 7 else { return }
        let reportId = bytes[0]
        guard reportId == 0x10 || reportId == 0x11 else { return }

        let slot = bytes[1]
        let subIdOrFeature = bytes[2]

        // 1. HID++ 1.0 Device Connection Event (0x41): receiver pushes wireless link sleep/wake!
        //    Bit 6 (0x40) of byte 4 == 1 means link disconnected (sleeping); 0 means connected (awake).
        if reportId == 0x10 && subIdOrFeature == 0x41 && slot >= 1 && slot <= 6 {
            let linkNotEstablished = (bytes[4] & 0x40) != 0
            DispatchQueue.main.async { [weak self] in
                self?.onEvent(.wirelessLinkChanged(productId: productId, slot: slot, isConnected: !linkNotEstablished))
            }
            return
        }

        // Ignore HID++ 1.0/2.0 error frames, IRoot replies, and register read/write replies
        if subIdOrFeature == 0x8F || subIdOrFeature == 0xFF || subIdOrFeature == 0x00 ||
            (reportId == 0x10 && (subIdOrFeature == 0x80 || subIdOrFeature == 0x81)) {
            return
        }

        // 2. Unsolicited HID++ 2.0 broadcast (`swId == 0` in low nibble of byte 3)
        let swId = bytes[3] & 0x0F
        let eventIdx = (bytes[3] >> 4) & 0x0F
        guard swId == 0x00 else { return }

        let key = FeatureKey(productId: productId, slot: slot)
        if eventIdx == 0x00,
           let known = featureMap[key],
           known.featureIndex == subIdOrFeature,
           let (percentage, charging) = HIDPPBatteryReader.decodeBatteryBroadcast(featureId: known.featureId, bytes: bytes) {
            // Pure hardware SSE push — deliver decoded battery directly with ZERO outgoing USB traffic!
            DispatchQueue.main.async { [weak self] in
                self?.onEvent(.batteryBroadcast(productId: productId, slot: slot, percentage: percentage, chargingState: charging))
            }
            return
        }

        // Other unsolicited HID++ broadcast (ignore during our own poll window + cooldown)
        let now = CFAbsoluteTimeGetCurrent()
        guard now >= suppressUntil, (now - lastActivityDispatchedAt) >= 8.0 else { return }
        scheduleActivityEvent(delay: 0.6)
    }

    private func scheduleTopologyEvent(delay: TimeInterval) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.topologyDebounceItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.onEvent(.topologyChanged)
            }
            self.topologyDebounceItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func scheduleActivityEvent(delay: TimeInterval) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.activityDebounceItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.lastActivityDispatchedAt = CFAbsoluteTimeGetCurrent()
                self.onEvent(.unsolicitedActivity)
            }
            self.activityDebounceItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    deinit {
        stop()
    }
}
