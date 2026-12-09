import Foundation
import IOKit
import IOKit.hid

/// Pure Swift IOKit HID++ 2.0 reader for Logitech wireless receivers (Lightspeed/Bolt/Unifying)
/// and wired Logitech HID++ devices. Accesses Vendor UsagePage 0xFF00 so macOS Input Monitoring is not required.
public final class HIDPPBatteryReader {
    private static let logitechVendorID = 0x046D
    private static let vendorUsagePage = 0xFF00
    private static let lightspeedReceiverPIDs: Set<Int> = [
        0xC539, 0xC53F, 0xC541, 0xC545, 0xC547, 0xC54D
    ]
    private static let multiSlotReceiverPIDs: Set<Int> = [
        0xC52B, 0xC52F, 0xC532, 0xC534, // Unifying / Nano
        0xC548 // Logi Bolt
    ]

    // HID++ 2.0 Feature IDs
    private static let featureDeviceNameType: UInt16 = 0x0005
    private static let featureBatteryStatus: UInt16 = 0x1000
    private static let featureBatteryVoltage: UInt16 = 0x1001
    private static let featureUnifiedBattery: UInt16 = 0x1004

    public struct PollResult {
        public let devices: [MouseBatteryDevice]
        public let receiverConnected: Bool
    }

    /// Performs a synchronous, fast (~40-80ms) HID++ 2.0 query of all connected Logitech devices.
    /// Must be called on a thread with an active RunLoop (or creates/drives the current thread's RunLoop).
    public static func pollAllDevices(previousDevices: [MouseBatteryDevice] = []) -> PollResult {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDVendorIDKey as String: logitechVendorID,
            kIOHIDDeviceUsagePageKey as String: vendorUsagePage
        ]
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
        let openMgr = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openMgr == kIOReturnSuccess else {
            return PollResult(devices: [], receiverConnected: false)
        }
        defer {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }

        guard let hidDevices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !hidDevices.isEmpty else {
            return PollResult(devices: [], receiverConnected: false)
        }

        var foundDevices: [MouseBatteryDevice] = []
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

            if isLightspeed {
                if let dev = queryDevice(session: session, pid: pid, slot: 1, isWired: false) {
                    foundDevices.append(dev)
                }
            } else if isMultiSlot {
                for slot: UInt8 in 1...6 {
                    if let dev = queryDevice(session: session, pid: pid, slot: slot, isWired: false) {
                        foundDevices.append(dev)
                    }
                }
            } else {
                // Direct USB wired Logitech device (e.g. PRO X SUPERLIGHT 2 SE plugged in via USB-C: 0xC09B)
                if let dev = queryDevice(session: session, pid: pid, slot: 0xFF, isWired: true) {
                    foundDevices.append(dev)
                }
            }
        }

        // Deduplicate if the same mouse is both wired (USB-C charging) and paired to receiver
        var deduped: [MouseBatteryDevice] = []
        for dev in foundDevices {
            if let existingIdx = deduped.firstIndex(where: { $0.name.caseInsensitiveCompare(dev.name) == .orderedSame }) {
                // Prefer wired or charging reading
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
            return PollResult(devices: sleepingDevices, receiverConnected: true)
        }

        return PollResult(devices: deduped, receiverConnected: anyReceiverOrDevice)
    }

    private static func queryDevice(session: DeviceSession, pid: Int, slot: UInt8, isWired: Bool) -> MouseBatteryDevice? {
        // 1. Try Unified Battery (0x1004) first (PRO X SUPERLIGHT 2 SE & modern Logitech devices)
        if let feat = session.getFeatureIndex(devIdx: slot, featureId: featureUnifiedBattery),
           let resp = session.request(devIdx: slot, featureIdx: feat, function: 0x01),
           resp.count >= 7, resp[2] != 0xFF, resp[2] != 0x8F {
            let soc = Int(resp[4])
            let rawCharge = resp[6]
            let charging = parseUnifiedChargingStatus(rawCharge)
            let name = session.getDeviceName(devIdx: slot) ?? "Logitech 鼠标"
            return MouseBatteryDevice(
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
        }

        // 2. Fallback: Battery Status (0x1000)
        if let feat = session.getFeatureIndex(devIdx: slot, featureId: featureBatteryStatus),
           let resp = session.request(devIdx: slot, featureIdx: feat, function: 0x00),
           resp.count >= 7, resp[2] != 0xFF, resp[2] != 0x8F {
            let soc = Int(resp[4])
            let rawStatus = resp[6]
            let charging = parseLegacyChargingStatus(rawStatus)
            let name = session.getDeviceName(devIdx: slot) ?? "Logitech 鼠标"
            return MouseBatteryDevice(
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
            return MouseBatteryDevice(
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
        }

        return nil
    }

    private static func parseUnifiedChargingStatus(_ code: UInt8) -> ChargingState {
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

    private static func parseLegacyChargingStatus(_ code: UInt8) -> ChargingState {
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
    private static func voltageToPercentage(millivolts mv: Int) -> Int {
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

    // MARK: - Low-level HID++ Session

    private final class DeviceSession {
        private let device: IOHIDDevice
        private var reportBuffer = [UInt8](repeating: 0, count: 64)
        private var pendingResponse: [UInt8]?
        private var expectedDevIdx: UInt8 = 0
        private var expectedFeatureIdx: UInt8 = 0
        private var expectedFuncSw: UInt8 = 0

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

            // Normal HID++ 2.0 response
            if bytes[2] == expectedFeatureIdx && bytes[3] == expectedFuncSw {
                pendingResponse = bytes
                CFRunLoopStop(CFRunLoopGetCurrent())
                return
            }
            // HID++ 2.0 error (0xFF)
            if bytes[2] == 0xFF && bytes[3] == expectedFeatureIdx && bytes[4] == expectedFuncSw {
                pendingResponse = bytes
                CFRunLoopStop(CFRunLoopGetCurrent())
                return
            }
            // HID++ 1.0 error (0x8F) — e.g. device offline / empty slot
            if bytes[2] == 0x8F && bytes[3] == expectedFeatureIdx && bytes[4] == expectedFuncSw {
                pendingResponse = bytes
                CFRunLoopStop(CFRunLoopGetCurrent())
                return
            }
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
            expectedDevIdx = devIdx
            expectedFeatureIdx = featureIdx
            expectedFuncSw = funcSw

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

/// Lightweight event-driven IOKit USB attach/detach & HID++ broadcast watcher (0% idle CPU).
public final class LogitechHardwareWatcher {
    private var manager: IOHIDManager?
    private let onHardwareEvent: () -> Void
    private var debounceWorkItem: DispatchWorkItem?
    private var inputBuffers: [IOHIDDevice: UnsafeMutablePointer<UInt8>] = [:]
    private var suppressUntil: CFAbsoluteTime = 0
    private var lastEventDispatchedAt: CFAbsoluteTime = 0

    public init(onHardwareEvent: @escaping () -> Void) {
        self.onHardwareEvent = onHardwareEvent
    }

    /// Suppress passive HID++ callbacks briefly while our own poll is exchanging reports.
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
            kIOHIDVendorIDKey as String: 0x046D,
            kIOHIDDeviceUsagePageKey as String: 0xFF00
        ]
        IOHIDManagerSetDeviceMatching(mgr, matching as CFDictionary)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            let watcher = Unmanaged<LogitechHardwareWatcher>.fromOpaque(context).takeUnretainedValue()
            watcher.registerPassiveReportListener(for: device)
            watcher.scheduleDebouncedEvent(delay: 0.8, bypassSuppression: true)
        }, ctx)

        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            let watcher = Unmanaged<LogitechHardwareWatcher>.fromOpaque(context).takeUnretainedValue()
            watcher.unregisterPassiveReportListener(for: device)
            watcher.scheduleDebouncedEvent(delay: 0.5, bypassSuppression: true)
        }, ctx)

        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = mgr
    }

    public func stop() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        for (_, buf) in inputBuffers {
            buf.deallocate()
        }
        inputBuffers.removeAll()
        if let mgr = manager {
            IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            manager = nil
        }
    }

    private func registerPassiveReportListener(for device: IOHIDDevice) {
        let maxOut = (IOHIDDeviceGetProperty(device, kIOHIDMaxOutputReportSizeKey as CFString) as? Int) ?? 0
        guard maxOut >= 20 else { return }
        guard inputBuffers[device] == nil else { return }

        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        buf.initialize(repeating: 0, count: 64)
        inputBuffers[device] = buf

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, buf, 64, { context, _, _, _, _, report, len in
            guard let context = context, len >= 7 else { return }
            let watcher = Unmanaged<LogitechHardwareWatcher>.fromOpaque(context).takeUnretainedValue()
            let now = CFAbsoluteTimeGetCurrent()
            guard now >= watcher.suppressUntil else { return }

            let reportId = report[0]
            let subIdOrFeature = report[2]
            // Never react to HID++ 1.0 (0x8F) or HID++ 2.0 (0xFF) error frames or IRoot (0x00) replies
            if subIdOrFeature == 0x8F || subIdOrFeature == 0xFF || subIdOrFeature == 0x00 {
                return
            }
            // Receiver wireless link connect/disconnect event (HID++ 1.0 sub-ID 0x41)
            let isLinkEvent = (reportId == 0x10 && subIdOrFeature == 0x41)
            // Unsolicited HID++ 2.0 broadcast notification (swId == 0 in low nibble of byte 3)
            let isUnsolicitedBroadcast = (reportId == 0x11 && (report[3] & 0x0F) == 0x00)

            if isLinkEvent || isUnsolicitedBroadcast {
                watcher.scheduleDebouncedEvent(delay: 0.6, bypassSuppression: false)
            }
        }, ctx)
    }

    private func unregisterPassiveReportListener(for device: IOHIDDevice) {
        if let buf = inputBuffers.removeValue(forKey: device) {
            buf.deallocate()
        }
    }

    private func scheduleDebouncedEvent(delay: TimeInterval, bypassSuppression: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if !bypassSuppression && (now - self.lastEventDispatchedAt) < 5.0 {
                return
            }
            self.debounceWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.lastEventDispatchedAt = CFAbsoluteTimeGetCurrent()
                self.onHardwareEvent()
            }
            self.debounceWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    deinit {
        stop()
    }
}
