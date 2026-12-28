import Foundation
import IOKit
import IOKit.hid

/// Events emitted from the single-`IOHIDManager` background RunLoop controller.
public enum HIDPPControllerEvent: Sendable {
    /// Complete or incremental snapshot update (from initial handshake, fast cached 1-packet poll, or USB change).
    case snapshotUpdated(snapshot: BatterySnapshot, syncLabel: String, forceWidgetReload: Bool, elapsedMs: Int)
}

/// Unified, single-`IOHIDManager` HID++ 2.0 controller running on one dedicated background `CFRunLoop` thread.
///
/// Key optimizations:
/// - Single persistent `IOHIDManager` + persistent `IOHIDDevice` handles (never re-enumerates USB on polls)
/// - Handshakes each connected `(device, slot)` ONCE and caches `(name, deviceKind, batteryFeatureId, featureIndex)`
/// - Subsequent refreshes send ONLY **1 single 20-byte `getStatus()` packet** (~6–10 ms vs ~58 ms full discovery)
/// - Enables HID++ 1.0 Register `0x00` Wireless Notifications ONCE on receiver attach
/// - Decodes incoming `0x1004`/`0x1000`/`0x1001` hardware broadcasts & `0x41` sleep/wake frames directly
public final class HIDPPController {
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
    private static let featureWirelessDeviceStatus: UInt16 = 0x1D4B

    private struct CachedSlotMetadata {
        let name: String
        let deviceKind: DeviceKind
        let featureId: UInt16
        let featureIndex: UInt8
        let wirelessStatusFeatureIndex: UInt8?
        let version: UInt8
        let supportsSoC: Bool
    }

    private final class ManagedHIDDevice {
        let device: IOHIDDevice
        let productId: Int
        let isLightspeed: Bool
        let isMultiSlot: Bool
        let inputBuffer: UnsafeMutablePointer<UInt8>
        var notificationsConfigured = false
        var slotCache: [UInt8: CachedSlotMetadata] = [:]
        var channels: [UInt8: BatteryChannel] = [:]
        func channel(_ slot: UInt8) -> BatteryChannel {
            if let existing = channels[slot] { return existing }
            let value = BatteryChannel()
            channels[slot] = value
            return value
        }

        var isReceiver: Bool { isLightspeed || isMultiSlot }

        init(device: IOHIDDevice, productId: Int) {
            self.device = device
            self.productId = productId
            self.isLightspeed = HIDPPController.lightspeedReceiverPIDs.contains(productId)
            self.isMultiSlot = HIDPPController.multiSlotReceiverPIDs.contains(productId)
            self.inputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
            self.inputBuffer.initialize(repeating: 0, count: 64)
        }

        deinit {
            inputBuffer.deallocate()
        }
    }

    private struct CallbackBox {
        weak var controller: HIDPPController?
        let managed: ManagedHIDDevice
    }

    private struct PendingRequest {
        let managed: ManagedHIDDevice
        let devIdx: UInt8
        let expectedSubOrFeature: UInt8
        let expectedAddrOrFuncSw: UInt8
        var response: [UInt8]?
    }

    private let onEvent: (HIDPPControllerEvent) -> Void
    private var workerThread: Thread?
    private var workerRunLoop: CFRunLoop?
    private let readySemaphore = DispatchSemaphore(value: 0)
    private var isStopped = false

    // Accessed exclusively on `workerThread`
    private var manager: IOHIDManager?
    private var managedDevices: [IOHIDDevice: ManagedHIDDevice] = [:]
    private var callbackBoxes: [IOHIDDevice: UnsafeMutablePointer<CallbackBox>] = [:]
    private var activeRequest: PendingRequest?
    private var swIdCounter: UInt8 = 1
    private var lastActivityPollAt: CFAbsoluteTime = 0
    private var pendingTopologyTimer: CFRunLoopTimer?
    private var pollTimer: CFRunLoopTimer?
    private var refreshing = false
    private var pendingRefresh: (reason: String, discovery: Bool, reload: Bool)?
    private var latestKnownDevices: [MouseBatteryDevice] = []

    public init(initialDevices: [MouseBatteryDevice] = [], onEvent: @escaping (HIDPPControllerEvent) -> Void) {
        self.latestKnownDevices = initialDevices
        self.onEvent = onEvent
    }

    public func start() {
        guard workerThread == nil else { return }
        isStopped = false
        let thread = Thread { [weak self] in
            self?.runLoopMain()
        }
        thread.name = "local.logibattery.hidpp"
        thread.qualityOfService = .utility
        self.workerThread = thread
        thread.start()
        _ = readySemaphore.wait(timeout: .now() + 2.0)
    }

    public func stop() {
        isStopped = true
        performOnWorker { [weak self] in
            self?.teardownOnWorker()
            if let rl = self?.workerRunLoop {
                CFRunLoopStop(rl)
            }
        }
        workerThread = nil
    }

    /// Triggers a refresh on the dedicated HID++ thread.
    /// When `fullDiscovery == false`, uses cached feature indexes for a single 20-byte packet (~6-10ms).
    public func requestRefresh(reason: String, fullDiscovery: Bool = false, forceWidgetReload: Bool = false) {
        performOnWorker { [weak self] in
            self?.refreshOnWorker(reason: reason, fullDiscovery: fullDiscovery, forceWidgetReload: forceWidgetReload)
        }
    }

    // MARK: - Dedicated RunLoop Thread

    private func runLoopMain() {
        let rl = CFRunLoopGetCurrent()!
        self.workerRunLoop = rl

        // Keep RunLoop alive with a dummy source
        var ctx = CFRunLoopSourceContext()
        let keepAliveSource = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &ctx)
        CFRunLoopAddSource(rl, keepAliveSource, .defaultMode)

        setupIOHIDManagerOnWorker(runLoop: rl)
        readySemaphore.signal()

        // Immediate initial snapshot using the already-matched devices
        refreshOnWorker(reason: "launch", fullDiscovery: true, forceWidgetReload: true)

        while !isStopped {
            autoreleasepool {
                _ = CFRunLoopRunInMode(.defaultMode, 60.0, false)
            }
        }

        teardownOnWorker()
        CFRunLoopRemoveSource(rl, keepAliveSource, .defaultMode)
    }

    private func performOnWorker(_ block: @escaping () -> Void) {
        guard let rl = workerRunLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    private func setupIOHIDManagerOnWorker(runLoop: CFRunLoop) {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDVendorIDKey as String: Self.logitechVendorID,
            kIOHIDDeviceUsagePageKey as String: Self.vendorUsagePage
        ]
        IOHIDManagerSetDeviceMatching(mgr, matching as CFDictionary)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            let ctrl = Unmanaged<HIDPPController>.fromOpaque(context).takeUnretainedValue()
            ctrl.handleDeviceMatchedOnWorker(device)
        }, selfPtr)

        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            let ctrl = Unmanaged<HIDPPController>.fromOpaque(context).takeUnretainedValue()
            ctrl.handleDeviceRemovedOnWorker(device)
        }, selfPtr)

        IOHIDManagerScheduleWithRunLoop(mgr, runLoop, CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = mgr

        // Pre-register any already connected devices synchronously before first refresh
        if let existing = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice> {
            for dev in existing {
                registerDeviceHandleOnWorker(dev)
            }
        }
    }

    private func teardownOnWorker() {
        if let timer = pendingTopologyTimer, let rl = workerRunLoop {
            CFRunLoopRemoveTimer(rl, timer, .defaultMode)
            pendingTopologyTimer = nil
        }
        if let timer = pollTimer { CFRunLoopTimerInvalidate(timer); pollTimer = nil }
        for (dev, boxPtr) in callbackBoxes {
            if let managed = managedDevices[dev] {
                IOHIDDeviceRegisterInputReportCallback(dev, managed.inputBuffer, 64, nil, nil)
            }
            IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
            boxPtr.deinitialize(count: 1)
            boxPtr.deallocate()
        }
        callbackBoxes.removeAll()
        managedDevices.removeAll()

        if let mgr = manager, let rl = workerRunLoop {
            IOHIDManagerUnscheduleFromRunLoop(mgr, rl, CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            manager = nil
        }
    }

    // MARK: - Persistent Device Handle Lifecycle

    @discardableResult
    private func registerDeviceHandleOnWorker(_ device: IOHIDDevice) -> Bool {
        guard managedDevices[device] == nil else { return false }
        let maxOut = (IOHIDDeviceGetProperty(device, kIOHIDMaxOutputReportSizeKey as CFString) as? Int) ?? 0
        guard maxOut >= 20 else { return false }

        let openRes = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openRes == kIOReturnSuccess else { return false }

        let pid = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int) ?? 0
        let managed = ManagedHIDDevice(device: device, productId: pid)

        // Seed last known devices from latest state for sleep & replug resilience
        for prev in latestKnownDevices where prev.productId == pid {
            managed.channels[prev.slot] = BatteryChannel(prev)
        }

        let boxPtr = UnsafeMutablePointer<CallbackBox>.allocate(capacity: 1)
        boxPtr.initialize(to: CallbackBox(controller: self, managed: managed))
        callbackBoxes[device] = boxPtr
        managedDevices[device] = managed

        IOHIDDeviceRegisterInputReportCallback(
            device,
            managed.inputBuffer,
            64,
            { context, _, _, _, _, report, len in
                guard let context = context, len >= 7 else { return }
                let box = context.assumingMemoryBound(to: CallbackBox.self).pointee
                guard let ctrl = box.controller else { return }
                let bytes = Array(UnsafeBufferPointer(start: report, count: len))
                ctrl.handleInputReportOnWorker(managed: box.managed, bytes: bytes)
            },
            boxPtr
        )
        return true
    }

    private func handleDeviceMatchedOnWorker(_ device: IOHIDDevice) {
        let newlyRegistered = registerDeviceHandleOnWorker(device)
        if newlyRegistered {
            scheduleDebouncedTopologyRefreshOnWorker(delay: 0.65)
        }
    }

    private func handleDeviceRemovedOnWorker(_ device: IOHIDDevice) {
        let removed = managedDevices.removeValue(forKey: device)
        if let managed = removed {
            // Preserve the last USB sample even when both endpoints are re-enumerated.
            for channel in managed.channels.values {
                if let d = channel.device { remember(d) }
            }
            IOHIDDeviceRegisterInputReportCallback(device, managed.inputBuffer, 64, nil, nil)
        }
        if let boxPtr = callbackBoxes.removeValue(forKey: device) {
            boxPtr.deinitialize(count: 1)
            boxPtr.deallocate()
        }
        if let removed {
            if !removed.isReceiver {
                // A rapid unplug/replug can otherwise disappear inside the debounce window.
                publish(label: "拔线", reload: false)
            }
            scheduleDebouncedTopologyRefreshOnWorker(delay: 0.35)
        }
    }

    private func scheduleDebouncedTopologyRefreshOnWorker(delay: TimeInterval) {
        guard let rl = workerRunLoop else { return }
        if let existing = pendingTopologyTimer {
            CFRunLoopRemoveTimer(rl, existing, .defaultMode)
            pendingTopologyTimer = nil
        }
        let fireDate = CFAbsoluteTimeGetCurrent() + delay
        let timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, fireDate, 0, 0, 0) { [weak self] _ in
            self?.pendingTopologyTimer = nil
            self?.refreshOnWorker(reason: "usbChange", fullDiscovery: true, forceWidgetReload: false)
        }
        pendingTopologyTimer = timer
        CFRunLoopAddTimer(rl, timer, .defaultMode)
    }

    // MARK: - Unified Input Report Router (Replies + Hardware SSE Stream)

    private func handleInputReportOnWorker(managed: ManagedHIDDevice, bytes: [UInt8]) {
        guard bytes.count >= 7 else { return }
        let reportId = bytes[0]
        guard reportId == 0x10 || reportId == 0x11 else { return }

        // 1. Check if this matches our currently awaited synchronous request
        if var req = activeRequest, req.managed === managed, bytes[1] == req.devIdx {
            let subOrFeat = bytes[2]
            if (subOrFeat == req.expectedSubOrFeature && bytes[3] == req.expectedAddrOrFuncSw) ||
               ((subOrFeat == 0xFF || subOrFeat == 0x8F) && bytes[3] == req.expectedSubOrFeature && bytes[4] == req.expectedAddrOrFuncSw) {
                req.response = bytes
                activeRequest = req
                return
            }
        }

        let slot = bytes[1]
        let subOrFeat = bytes[2]

        // 2. HID++ 1.0 Device Connection Event (0x41) — wireless sleep / wake!
        if reportId == 0x10 && subOrFeat == 0x41 && slot >= 1 && slot <= 6 {
            let linkDown = (bytes[4] & 0x40) != 0
            if linkDown {
                managed.channel(slot).sleep()
                publish(label: "休眠零轮询", reload: false)
            } else {
                requestSlotRefresh(managed, slot: slot, reason: "linkWake")
            }
            return
        }

        // Ignore error frames, IRoot, and register replies
        if subOrFeat == 0x8F || subOrFeat == 0xFF || subOrFeat == 0x00 ||
            (reportId == 0x10 && (subOrFeat == 0x80 || subOrFeat == 0x81)) {
            return
        }

        // 3. Unsolicited HID++ 2.0 Hardware Broadcast (`swId == 0`)
        let swId = bytes[3] & 0x0F
        let eventIdx = (bytes[3] >> 4) & 0x0F
        guard swId == 0x00 else { return }

        if eventIdx == 0x00,
           let cached = managed.slotCache[slot],
           cached.featureIndex == subOrFeat,
           let reading = Self.decodeBatteryBroadcast(featureId: cached.featureId, bytes: bytes,
                supportsSoC: cached.supportsSoC, version: cached.version),
           let known = managed.channels[slot]?.device {
            managed.channel(slot).receive(reading, for: known, at: Date())
            publish(label: "硬件推送", reload: false)
            return
        }

        let isWirelessStatusEvent = (managed.slotCache[slot]?.wirelessStatusFeatureIndex == subOrFeat)
        if isWirelessStatusEvent || managed.channels[slot]?.device?.isSleeping == true {
            lastActivityPollAt = CFAbsoluteTimeGetCurrent()
            requestSlotRefresh(managed, slot: slot, reason: "linkWake")
            return
        }

        // Other unsolicited broadcast (only trigger cached 1-packet sync with >= 10s cooldown & not mid-request)
        let now = CFAbsoluteTimeGetCurrent()
        guard activeRequest == nil, (now - lastActivityPollAt) >= 10.0 else { return }
        lastActivityPollAt = now
        requestSlotRefresh(managed, slot: slot, reason: "hardwareEvent")
    }

    // Process wake-ups only on the originating endpoint. HID report callbacks
    // may run inside requestLong's nested run loop, so never nest two requests.
    private func requestSlotRefresh(_ managed: ManagedHIDDevice, slot: UInt8, reason: String) {
        guard managed.isReceiver ? (1...6).contains(slot) : slot == 0xFF else { return }
        managed.channel(slot).requestProbe()
        requestRefresh(reason: reason)
    }

    private func refreshOnWorker(reason: String, fullDiscovery: Bool, forceWidgetReload: Bool) {
        guard !isStopped else { return }
        if refreshing {
            let previous = pendingRefresh
            // Targeted link probes stay queued on the channels themselves.
            let priority = ["hardwareEvent", "linkWake", "heartbeat", "menuOpen", "inputWake",
                            "widgetTap", "manual", "usbChange", "wake"]
            let prior = previous?.reason ?? reason
            let next = (priority.firstIndex(of: prior) ?? 0) > (priority.firstIndex(of: reason) ?? 0) ? prior : reason
            pendingRefresh = (next, fullDiscovery || previous?.discovery == true, forceWidgetReload || previous?.reload == true)
            return
        }
        refreshing = true
        defer {
            refreshing = false
            if let pending = pendingRefresh {
                pendingRefresh = nil
                requestRefresh(reason: pending.reason, fullDiscovery: pending.discovery, forceWidgetReload: pending.reload)
            }
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        for managed in Array(managedDevices.values) {
            let slots: [UInt8]
            if managed.isLightspeed { slots = [1] }
            else if managed.isMultiSlot {
                let known = Set(managed.slotCache.keys).union(managed.channels.keys)
                slots = fullDiscovery || known.isEmpty ? [1, 2, 3, 4, 5, 6] : known.sorted()
            } else { slots = [0xFF] }

            var checkNotifications = managed.isReceiver && (!managed.notificationsConfigured || reason == "wake" || fullDiscovery)
            for slot in slots {
                guard !isStopped, managedDevices[managed.device] === managed else { break }
                let channel = managed.channel(slot)
                guard channel.shouldQuery(reason: reason, at: Date()) else { continue }
                if checkNotifications {
                    checkNotifications = false
                    managed.notificationsConfigured = ensureWirelessNotificationsEnabled(on: managed)
                    guard managedDevices[managed.device] === managed,
                          channel.shouldQuery(reason: reason, at: Date()) else { continue }
                }
                let revision = channel.revision
                let sample = querySlot(on: managed, slot: slot, isWired: !managed.isReceiver,
                                       forceRediscover: fullDiscovery || channel.failures >= 2)
                // A sleep event or newer broadcast may have arrived during this request.
                guard managedDevices[managed.device] === managed, revision == channel.revision else { continue }
                if let (identity, reading) = sample {
                    channel.receive(reading, for: identity, at: Date())
                } else if channel.device != nil || !managed.isMultiSlot {
                    channel.miss(wired: !managed.isReceiver, at: Date())
                } else {
                    managed.channels[slot] = nil  // unpaired receiver slot
                }
            }
        }
        let label: String
        switch reason {
        case "linkWake": label = "唤醒推送"
        case "inputWake": label = "唤醒同步"
        case "menuOpen": label = "即时同步"
        case "usbChange": label = "插拔事件"
        case "heartbeat": label = "心跳兜底"
        case "manual", "widgetTap": label = "手动刷新"
        default: label = "事件驱动"
        }
        publish(label: label, reload: forceWidgetReload, elapsed: Int((CFAbsoluteTimeGetCurrent() - t0) * 1000))
    }

    private func remember(_ d: MouseBatteryDevice) {
        if let idx = latestKnownDevices.firstIndex(where: { $0.productId == d.productId && $0.slot == d.slot }) {
            if latestKnownDevices[idx].updatedAt <= d.updatedAt { latestKnownDevices[idx] = d }
        } else {
            latestKnownDevices.append(d)
        }
        BatteryChannel.synchronizeCache(&latestKnownDevices, from: d)
    }

    private func publish(label: String, reload: Bool, elapsed: Int = 0) {
        guard !isStopped else { return }
        let channels = managedDevices.values.flatMap { $0.channels.values }
        let devices = BatteryChannel.visibleDevices(channels)
        for channel in channels {
            if let d = channel.device { remember(d) }
        }
        let snapshot = BatterySnapshot(devices: devices, receiverConnected: managedDevices.values.contains { $0.isReceiver })
        emitEvent(.snapshotUpdated(snapshot: snapshot, syncLabel: label, forceWidgetReload: reload, elapsedMs: elapsed))
        if let timer = pollTimer { CFRunLoopTimerInvalidate(timer); pollTimer = nil }
        guard let rl = workerRunLoop, let deadline = channels.compactMap(\.nextPoll).min() else { return }
        let timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, deadline.timeIntervalSinceReferenceDate,
                                                   0, 0, 0) { [weak self] _ in
            self?.refreshOnWorker(reason: "heartbeat", fullDiscovery: false, forceWidgetReload: false)
        }
        pollTimer = timer
        CFRunLoopAddTimer(rl, timer, .defaultMode)
    }

    private func querySlot(
        on managed: ManagedHIDDevice,
        slot: UInt8,
        isWired: Bool,
        forceRediscover: Bool
    ) -> (MouseBatteryDevice, BatteryReading)? {
        func sample(_ cached: CachedSlotMetadata, _ reading: BatteryReading) -> (MouseBatteryDevice, BatteryReading) {
            let device = MouseBatteryDevice(
                id: "\(managed.productId)-\(slot)-\(cached.name)", name: cached.name,
                deviceKind: cached.deviceKind, percentage: reading.percentage, chargingState: reading.state,
                isWired: isWired, isSleeping: false, productId: managed.productId, slot: slot)
            return (device, reading)
        }
        if !forceRediscover, let cached = managed.slotCache[slot] {
            guard let reading = readBatteryOnly(on: managed, slot: slot, featureId: cached.featureId,
                featureIndex: cached.featureIndex, supportsSoC: cached.supportsSoC, version: cached.version) else { return nil }
            return sample(cached, reading)
        }
        for featureId in [Self.featureUnifiedBattery, Self.featureBatteryStatus, Self.featureBatteryVoltage] {
            guard let feature = getFeature(on: managed, devIdx: slot, featureId: featureId) else { continue }
            let supportsSoC = featureId != Self.featureUnifiedBattery ||
                queryUnifiedBatterySupportsSoC(on: managed, slot: slot, featureIndex: feature.index)
            guard let reading = readBatteryOnly(on: managed, slot: slot, featureId: featureId,
                featureIndex: feature.index, supportsSoC: supportsSoC, version: feature.version) else { continue }
            let (name, kind) = getDeviceNameAndKind(on: managed, devIdx: slot)
            let wireless = isWired ? nil : getFeature(on: managed, devIdx: slot, featureId: Self.featureWirelessDeviceStatus)?.index
            let cached = CachedSlotMetadata(name: name ?? managed.slotCache[slot]?.name ?? "Logitech 设备",
                deviceKind: kind, featureId: featureId, featureIndex: feature.index,
                wirelessStatusFeatureIndex: wireless, version: feature.version, supportsSoC: supportsSoC)
            managed.slotCache[slot] = cached
            return sample(cached, reading)
        }
        return nil
    }

    private func queryUnifiedBatterySupportsSoC(
        on managed: ManagedHIDDevice,
        slot: UInt8,
        featureIndex: UInt8
    ) -> Bool {
        guard let resp = requestLong(on: managed, devIdx: slot, featureIdx: featureIndex, function: 0x00),
              resp.count >= 6, resp[2] != 0xFF, resp[2] != 0x8F else {
            return true
        }
        // 0x1004 get_capabilities(): bytes[5] bit 1 (0x02) = state_of_charge supported
        return (resp[5] & 0x02) != 0
    }

    private func readBatteryOnly(
        on managed: ManagedHIDDevice,
        slot: UInt8,
        featureId: UInt16,
        featureIndex: UInt8,
        supportsSoC: Bool, version: UInt8
    ) -> BatteryReading? {
        let fn: UInt8 = (featureId == Self.featureUnifiedBattery) ? 0x01 : 0x00
        guard let resp = requestLong(on: managed, devIdx: slot, featureIdx: featureIndex, function: fn),
              resp.count >= 7, resp[2] != 0xFF, resp[2] != 0x8F else {
            return nil
        }
        return Self.decodeBatteryBroadcast(featureId: featureId, bytes: resp, supportsSoC: supportsSoC, version: version)
    }

    // MARK: - Low-Level HID++ 1.0 / 2.0 Wire Protocol

    @discardableResult
    private func ensureWirelessNotificationsEnabled(on managed: ManagedHIDDevice) -> Bool {
        guard let cur = requestShort(on: managed, devIdx: 0xFF, subId: 0x81, address: 0x00, params: [0, 0, 0], timeout: 0.15),
              cur.count >= 7, cur[2] == 0x81, cur[3] == 0x00 else {
            return false
        }
        let p0 = cur[4], p1 = cur[5], p2 = cur[6]
        // 0x01 = Wireless notifications (0x41), 0x08 = Software present (forwards HID++ 2.0 broadcasts)
        let desiredMask: UInt8 = 0x09
        if (p1 & desiredMask) == desiredMask { return true }
        if let ack = requestShort(on: managed, devIdx: 0xFF, subId: 0x80, address: 0x00, params: [p0, p1 | desiredMask, p2], timeout: 0.15),
           ack.count >= 4, ack[2] == 0x80 {
            return true
        }
        if (p1 & 0x01) != 0 { return true }
        let fallbackAck = requestShort(on: managed, devIdx: 0xFF, subId: 0x80, address: 0x00, params: [p0, p1 | 0x01, p2], timeout: 0.15)
        return fallbackAck != nil && (fallbackAck?.count ?? 0) >= 4 && fallbackAck?[2] == 0x80
    }

    /// Reads the kernel `IOHIDEventServiceUserClient` `EnqueueEventCount` for Logitech Generic Desktop HID interfaces.
    /// Zero TCC / Input Monitoring permissions required and sends zero USB/RF packets (will never wake a sleeping mouse).
    public static func readLogitechHIDEnqueueCount(forProductIds productIds: Set<Int>? = nil) -> UInt64 {
        guard let matching = IOServiceMatching("IOHIDInterface") else { return 0 }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(iter) }

        var total: UInt64 = 0
        while case let service = IOIteratorNext(iter), service != 0 {
            defer { IOObjectRelease(service) }
            let vid = (IORegistryEntryCreateCFProperty(service, kIOHIDVendorIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int) ?? 0
            guard vid == logitechVendorID else { continue }
            if let pids = productIds, !pids.isEmpty {
                let pid = (IORegistryEntryCreateCFProperty(service, kIOHIDProductIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int) ?? 0
                guard pids.contains(pid) else { continue }
            }
            let usagePage = (IORegistryEntryCreateCFProperty(service, kIOHIDPrimaryUsagePageKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int) ?? 0
            guard usagePage == 0x01 else { continue }

            var childIter: io_iterator_t = 0
            guard IORegistryEntryCreateIterator(service, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &childIter) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(childIter) }

            while case let child = IOIteratorNext(childIter), child != 0 {
                defer { IOObjectRelease(child) }
                if let dbg = IORegistryEntryCreateCFProperty(child, "DebugState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
                   let count = (dbg["EnqueueEventCount"] as? NSNumber)?.uint64Value {
                    total &+= count
                }
            }
        }
        return total
    }

    private func requestShort(
        on managed: ManagedHIDDevice,
        devIdx: UInt8,
        subId: UInt8,
        address: UInt8,
        params: [UInt8],
        timeout: Double
    ) -> [UInt8]? {
        var packet = [UInt8](repeating: 0, count: 7)
        packet[0] = 0x10
        packet[1] = devIdx
        packet[2] = subId
        packet[3] = address
        for (i, b) in params.prefix(3).enumerated() { packet[4 + i] = b }

        activeRequest = PendingRequest(
            managed: managed,
            devIdx: devIdx,
            expectedSubOrFeature: subId,
            expectedAddrOrFuncSw: address,
            response: nil
        )
        defer { activeRequest = nil }

        let res = IOHIDDeviceSetReport(managed.device, kIOHIDReportTypeOutput, CFIndex(0x10), packet, packet.count)
        guard res == kIOReturnSuccess else { return nil }

        let deadline = CFAbsoluteTimeGetCurrent() + timeout
        while activeRequest?.response == nil && CFAbsoluteTimeGetCurrent() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.02, true)
        }
        return activeRequest?.response
    }

    /// Rotates HID++ 2.0 software ID across 1...15 (never 0, which is reserved for unsolicited broadcasts)
    /// so a delayed reply from a timed-out request can never be misattributed to a subsequent feature probe.
    private func nextSwId() -> UInt8 {
        let current = swIdCounter
        swIdCounter = (swIdCounter >= 0x0F) ? 1 : (swIdCounter + 1)
        return current
    }

    private func requestLong(
        on managed: ManagedHIDDevice,
        devIdx: UInt8,
        featureIdx: UInt8,
        function: UInt8,
        params: [UInt8] = [],
        timeout: Double = 0.40
    ) -> [UInt8]? {
        let swId = nextSwId()
        let funcSw = (function << 4) | swId
        var packet = [UInt8](repeating: 0, count: 20)
        packet[0] = 0x11
        packet[1] = devIdx
        packet[2] = featureIdx
        packet[3] = funcSw
        for (i, b) in params.prefix(16).enumerated() { packet[4 + i] = b }

        activeRequest = PendingRequest(
            managed: managed,
            devIdx: devIdx,
            expectedSubOrFeature: featureIdx,
            expectedAddrOrFuncSw: funcSw,
            response: nil
        )
        defer { activeRequest = nil }

        let res = IOHIDDeviceSetReport(managed.device, kIOHIDReportTypeOutput, CFIndex(0x11), packet, packet.count)
        guard res == kIOReturnSuccess else { return nil }

        let deadline = CFAbsoluteTimeGetCurrent() + timeout
        while activeRequest?.response == nil && CFAbsoluteTimeGetCurrent() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.02, true)
        }
        return activeRequest?.response
    }

    private func getFeature(on managed: ManagedHIDDevice, devIdx: UInt8, featureId: UInt16) -> (index: UInt8, version: UInt8)? {
        let hi = UInt8((featureId >> 8) & 0xFF)
        let lo = UInt8(featureId & 0xFF)
        guard let resp = requestLong(on: managed, devIdx: devIdx, featureIdx: 0x00, function: 0x00, params: [hi, lo]),
              resp.count >= 5, resp[2] != 0xFF, resp[2] != 0x8F, resp[4] != 0x00 else {
            return nil
        }
        return (resp[4], resp.count >= 7 ? resp[6] : 0)
    }

    private func getDeviceNameAndKind(on managed: ManagedHIDDevice, devIdx: UInt8) -> (String?, DeviceKind) {
        guard let feat = getFeature(on: managed, devIdx: devIdx, featureId: Self.featureDeviceNameType)?.index else {
            return (nil, .mouse)
        }

        // Function 0x02: getDeviceType() -> standard HID++ 2.0 device kind (mouse / keyboard / headset / etc.)
        var kind: DeviceKind = .mouse
        if let typeResp = requestLong(on: managed, devIdx: devIdx, featureIdx: feat, function: 0x02),
           typeResp.count >= 5, typeResp[2] != 0xFF, typeResp[2] != 0x8F {
            kind = DeviceKind.fromHIDPPDeviceType(typeResp[4])
        }

        // Function 0x00 / 0x01: getCount() + getDeviceName(offset)
        guard let lenResp = requestLong(on: managed, devIdx: devIdx, featureIdx: feat, function: 0x00),
              lenResp.count >= 5, lenResp[2] != 0xFF, lenResp[2] != 0x8F else {
            return (nil, kind)
        }
        let totalLen = Int(lenResp[4])
        guard totalLen > 0 && totalLen <= 64 else { return (nil, kind) }

        var nameBytes: [UInt8] = []
        while nameBytes.count < totalLen {
            guard let chunk = requestLong(on: managed, devIdx: devIdx, featureIdx: feat, function: 0x01, params: [UInt8(nameBytes.count)]),
                  chunk.count >= 5, chunk[2] != 0xFF, chunk[2] != 0x8F else {
                break
            }
            let remaining = totalLen - nameBytes.count
            let take = min(remaining, chunk.count - 4)
            nameBytes.append(contentsOf: chunk[4..<(4 + take)])
        }
        let name = String(bytes: nameBytes, encoding: .utf8)?
            .trimmingCharacters(in: CharacterSet.controlCharacters.union(.whitespacesAndNewlines))
        return (name, kind)
    }

    private func emitEvent(_ event: HIDPPControllerEvent) {
        DispatchQueue.main.async { [weak self] in
            self?.onEvent(event)
        }
    }

    // MARK: - Payload Decoding

    static func parseUnifiedChargingStatus(_ code: UInt8) -> ChargingState {
        switch code {
        case 0: return .discharging
        case 1, 5: return .recharging  // G HUB 2026.8 unified battery charging mask 0x26
        case 2: return .slowRecharge
        case 3: return .full
        case 4: return .error
        default: return .unknown
        }
    }

    static func parseLegacyChargingStatus(_ code: UInt8) -> ChargingState {
        switch code {
        case 0: return .discharging
        case 1: return .recharging
        case 2: return .almostFull
        case 3: return .full
        case 4: return .slowRecharge
        case 5, 6: return .error
        default: return .unknown
        }
    }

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

    static func approximateUnifiedLevel(_ levelMask: UInt8) -> Int? {
        if (levelMask & 0x08) != 0 { return 90 } // Full
        if (levelMask & 0x04) != 0 { return 50 } // Good
        if (levelMask & 0x02) != 0 { return 20 } // Low
        if (levelMask & 0x01) != 0 { return 5 }  // Critical
        return nil
    }

    static func decodeBatteryBroadcast(featureId: UInt16, bytes: [UInt8], supportsSoC: Bool = true, version: UInt8 = 0) -> BatteryReading? {
        guard bytes.count >= 7 else { return nil }
        switch featureId {
        case featureUnifiedBattery:
            let rawSoc = Int(bytes[4])
            let levelMask = bytes[5]
            let soc: Int
            var source = BatteryDetails.Source.percentage
            if supportsSoC && rawSoc > 0 && rawSoc <= 100 {
                soc = rawSoc
            } else if !supportsSoC, let approx = approximateUnifiedLevel(levelMask) {
                source = .level
                soc = approx
            } else if rawSoc == 0, (levelMask & 0x0E) != 0, let approx = approximateUnifiedLevel(levelMask) {
                // Non-critical level with 0 SoC indicates coarse-level-only reporting
                source = .level
                soc = approx
            } else if supportsSoC && rawSoc <= 100 {
                soc = rawSoc
            } else {
                return nil
            }
            let code = bytes[6] & 0x07
            let details = BatteryDetails(source: source, featureVersion: version, statusCode: code,
                externalPower: bytes.count > 7 ? bytes[7] & 0x07 : nil,
                fastCharging: version >= 4 && bytes.count > 8 ? bytes[8] & 1 : nil,
                removableBattery: version >= 5 && bytes.count > 9 ? bytes[9] & 1 : nil)
            return BatteryReading(percentage: soc, state: parseUnifiedChargingStatus(code), details: details)
        case featureBatteryStatus:
            let soc = Int(bytes[4])
            guard soc <= 100 else { return nil }
            return BatteryReading(percentage: soc, state: parseLegacyChargingStatus(bytes[6]),
                details: BatteryDetails(source: .percentage, featureVersion: version, statusCode: bytes[6]))
        case featureBatteryVoltage:
            let mv = (Int(bytes[4]) << 8) | Int(bytes[5])
            guard mv >= 2500 && mv <= 5000 else { return nil }
            let flags = bytes[6]
            let state: ChargingState
            if flags & 0x80 == 0 { state = .discharging }
            else {
                switch flags & 0x07 {
                case 0: state = flags & 0x10 != 0 ? .slowRecharge : .recharging
                case 1: state = .full
                case 2: state = .error
                default: state = .unknown
                }
            }
            return BatteryReading(percentage: state == .full ? 100 : voltageToPercentage(millivolts: mv),
                state: state, details: BatteryDetails(source: .voltage, featureVersion: version,
                    statusCode: flags, fastCharging: (flags >> 3) & 1, millivolts: mv))
        default:
            return nil
        }
    }
}
