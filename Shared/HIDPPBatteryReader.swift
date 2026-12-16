import Foundation
import IOKit
import IOKit.hid

/// Events emitted from the single-`IOHIDManager` background RunLoop controller.
public enum HIDPPControllerEvent: Sendable {
    /// Complete or incremental snapshot update (from initial handshake, fast cached 1-packet poll, or USB change).
    case snapshotUpdated(snapshot: BatterySnapshot, syncLabel: String, forceWidgetReload: Bool, elapsedMs: Int)
    /// Direct hardware SSE battery broadcast (`swId == 0`) decoded with zero outgoing USB packets.
    case batteryBroadcast(productId: Int, slot: UInt8, percentage: Int, chargingState: ChargingState)
    /// Receiver pushed HID++ 1.0 `0x41` wireless link-down (mouse entered sleep) — caller stops heartbeat timer.
    case deviceEnteredSleep(productId: Int, slot: UInt8)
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
        let isWired: Bool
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
        var lastKnownDevices: [UInt8: MouseBatteryDevice] = [:]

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
            managed.lastKnownDevices[prev.slot] = prev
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
            IOHIDDeviceRegisterInputReportCallback(device, managed.inputBuffer, 64, nil, nil)
        }
        if let boxPtr = callbackBoxes.removeValue(forKey: device) {
            boxPtr.deinitialize(count: 1)
            boxPtr.deallocate()
        }
        if removed != nil {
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
                if var known = managed.lastKnownDevices[slot] {
                    known.isSleeping = true
                    known.chargingState = .discharging
                    known.isWired = false
                    managed.lastKnownDevices[slot] = known
                }
                emitEvent(.deviceEnteredSleep(productId: managed.productId, slot: slot))
            } else {
                // Mouse woke up — fast 1-packet cached refresh (or discover if unseen slot)
                let needDiscovery = (managed.slotCache[slot] == nil)
                performOnWorker { [weak self] in
                    self?.refreshOnWorker(reason: "linkWake", fullDiscovery: needDiscovery, forceWidgetReload: false)
                }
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
           let (percentage, charging) = Self.decodeBatteryBroadcast(
               featureId: cached.featureId,
               bytes: bytes,
               supportsSoC: cached.supportsSoC
           ) {
            if var known = managed.lastKnownDevices[slot] {
                known.percentage = percentage
                known.chargingState = charging
                known.isSleeping = false
                known.updatedAt = Date()
                managed.lastKnownDevices[slot] = known
                recordLatestKnownDevice(known)
            }
            emitEvent(.batteryBroadcast(productId: managed.productId, slot: slot, percentage: percentage, chargingState: charging))
            return
        }

        // 0x1D4B Wireless Device Status broadcast or any broadcast from a currently sleeping slot -> immediate wake sync
        let isWirelessStatusEvent = (managed.slotCache[slot]?.wirelessStatusFeatureIndex == subOrFeat)
        let wasSleeping = (managed.lastKnownDevices[slot]?.isSleeping == true)
        if isWirelessStatusEvent || wasSleeping {
            lastActivityPollAt = CFAbsoluteTimeGetCurrent()
            let needDiscovery = (managed.slotCache[slot] == nil)
            performOnWorker { [weak self] in
                self?.refreshOnWorker(reason: "linkWake", fullDiscovery: needDiscovery, forceWidgetReload: false)
            }
            return
        }

        // Other unsolicited broadcast (only trigger cached 1-packet sync with >= 10s cooldown & not mid-request)
        let now = CFAbsoluteTimeGetCurrent()
        guard activeRequest == nil, (now - lastActivityPollAt) >= 10.0 else { return }
        lastActivityPollAt = now
        performOnWorker { [weak self] in
            self?.refreshOnWorker(reason: "hardwareEvent", fullDiscovery: false, forceWidgetReload: false)
        }
    }

    // MARK: - Fast Cached Query (1 Packet) vs First-Time Handshake

    private func refreshOnWorker(reason: String, fullDiscovery: Bool, forceWidgetReload: Bool) {
        let t0 = CFAbsoluteTimeGetCurrent()
        var foundDevices: [MouseBatteryDevice] = []
        let anyDevicePresent = !managedDevices.isEmpty

        let shouldReverifyNotifications = (reason == "wake" || fullDiscovery)
        for managed in managedDevices.values {
            if managed.isReceiver {
                if shouldReverifyNotifications {
                    managed.notificationsConfigured = false
                }
                if !managed.notificationsConfigured {
                    if ensureWirelessNotificationsEnabled(on: managed) {
                        managed.notificationsConfigured = true
                    }
                }
            }

            let candidateSlots: [UInt8]
            if managed.isLightspeed {
                candidateSlots = [1]
            } else if managed.isMultiSlot {
                let knownSlots = Set(managed.slotCache.keys).union(managed.lastKnownDevices.keys)
                if !fullDiscovery && !knownSlots.isEmpty {
                    candidateSlots = knownSlots.sorted()
                } else {
                    candidateSlots = [1, 2, 3, 4, 5, 6]
                }
            } else {
                candidateSlots = [0xFF]
            }

            for slot in candidateSlots {
                if let device = querySlot(on: managed, slot: slot, isWired: !managed.isReceiver, forceRediscover: fullDiscovery) {
                    managed.lastKnownDevices[slot] = device
                    recordLatestKnownDevice(device)
                    foundDevices.append(device)
                } else if let prev = managed.lastKnownDevices[slot] {
                    // Preserve cached device as sleeping if receiver is still plugged in
                    let sleeping = MouseBatteryDevice(
                        id: prev.id,
                        name: prev.name,
                        deviceKind: prev.deviceKind,
                        percentage: prev.percentage,
                        chargingState: .discharging,
                        isWired: false,
                        isSleeping: true,
                        productId: prev.productId,
                        slot: prev.slot,
                        updatedAt: prev.updatedAt
                    )
                    managed.lastKnownDevices[slot] = sleeping
                    foundDevices.append(sleeping)
                }
            }
        }

        // Deduplicate if the same mouse is plugged in via USB-C cable AND paired to receiver
        var deduped: [MouseBatteryDevice] = []
        for dev in foundDevices {
            if let existingIdx = deduped.firstIndex(where: { $0.name.caseInsensitiveCompare(dev.name) == .orderedSame }) {
                let existing = deduped[existingIdx]
                let preferNew: Bool
                if dev.isWired != existing.isWired {
                    preferNew = dev.isWired
                } else if dev.chargingState.isCharging != existing.chargingState.isCharging {
                    preferNew = dev.chargingState.isCharging
                } else {
                    preferNew = existing.isSleeping && !dev.isSleeping
                }
                if preferNew {
                    deduped[existingIdx] = dev
                }
            } else {
                deduped.append(dev)
            }
        }

        // Stable ordering: active before sleeping, then name
        deduped.sort { a, b in
            if a.isSleeping != b.isSleeping { return !a.isSleeping }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        let snapshot = BatterySnapshot(
            devices: deduped,
            receiverConnected: anyDevicePresent,
            lastPollAt: Date()
        )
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

        emitEvent(.snapshotUpdated(snapshot: snapshot, syncLabel: label, forceWidgetReload: forceWidgetReload, elapsedMs: elapsedMs))
    }

    private func recordLatestKnownDevice(_ device: MouseBatteryDevice) {
        if let idx = latestKnownDevices.firstIndex(where: { $0.productId == device.productId && $0.slot == device.slot }) {
            latestKnownDevices[idx] = device
        } else {
            latestKnownDevices.append(device)
        }
        // Keep same-named wired/wireless entries synchronized so switching cable <-> receiver
        // never flashes a stale pre-charge percentage if the mouse hasn't woken up yet.
        for i in latestKnownDevices.indices {
            guard latestKnownDevices[i].name.caseInsensitiveCompare(device.name) == .orderedSame,
                  !(latestKnownDevices[i].productId == device.productId && latestKnownDevices[i].slot == device.slot) else {
                continue
            }
            if device.updatedAt >= latestKnownDevices[i].updatedAt {
                latestKnownDevices[i].percentage = device.percentage
                latestKnownDevices[i].updatedAt = device.updatedAt
            }
        }
    }

    /// Fast path: if `(managed, slot)` already has cached `(name, deviceKind, featureId, featureIndex)`,
    /// sends ONLY **1 single 20-byte packet** (~6-10ms). Falls back to full discovery if cache missing or stale.
    private func querySlot(
        on managed: ManagedHIDDevice,
        slot: UInt8,
        isWired: Bool,
        forceRediscover: Bool
    ) -> MouseBatteryDevice? {
        if !forceRediscover, let cached = managed.slotCache[slot] {
            if let (pct, charging) = readBatteryOnly(
                on: managed,
                slot: slot,
                featureId: cached.featureId,
                featureIndex: cached.featureIndex,
                supportsSoC: cached.supportsSoC
            ) {
                return MouseBatteryDevice(
                    id: "\(managed.productId)-\(slot)-\(cached.name)",
                    name: cached.name,
                    deviceKind: cached.deviceKind,
                    percentage: pct,
                    chargingState: charging,
                    isWired: isWired,
                    isSleeping: false,
                    productId: managed.productId,
                    slot: slot,
                    updatedAt: Date()
                )
            }
            // Device likely sleeping or feature table changed — don't spam rediscovery if offline
            return nil
        }

        // Full discovery handshake (performed once per device connection)
        let featureCandidates: [UInt16] = [
            Self.featureUnifiedBattery,
            Self.featureBatteryStatus,
            Self.featureBatteryVoltage
        ]

        for featureId in featureCandidates {
            guard let featIdx = getFeatureIndex(on: managed, devIdx: slot, featureId: featureId) else {
                continue
            }
            let supportsSoC: Bool
            if featureId == Self.featureUnifiedBattery {
                supportsSoC = queryUnifiedBatterySupportsSoC(on: managed, slot: slot, featureIndex: featIdx)
            } else {
                supportsSoC = true
            }
            guard let (pct, charging) = readBatteryOnly(
                on: managed,
                slot: slot,
                featureId: featureId,
                featureIndex: featIdx,
                supportsSoC: supportsSoC
            ) else {
                continue
            }
            let (name, kind) = getDeviceNameAndKind(on: managed, devIdx: slot)
            let wirelessStatusIdx = isWired ? nil : getFeatureIndex(on: managed, devIdx: slot, featureId: Self.featureWirelessDeviceStatus)
            let finalName = name ?? "Logitech 设备"
            managed.slotCache[slot] = CachedSlotMetadata(
                name: finalName,
                deviceKind: kind,
                featureId: featureId,
                featureIndex: featIdx,
                wirelessStatusFeatureIndex: wirelessStatusIdx,
                isWired: isWired,
                supportsSoC: supportsSoC
            )
            return MouseBatteryDevice(
                id: "\(managed.productId)-\(slot)-\(finalName)",
                name: finalName,
                deviceKind: kind,
                percentage: pct,
                chargingState: charging,
                isWired: isWired,
                isSleeping: false,
                productId: managed.productId,
                slot: slot,
                updatedAt: Date()
            )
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
        supportsSoC: Bool
    ) -> (Int, ChargingState)? {
        let fn: UInt8 = (featureId == Self.featureUnifiedBattery) ? 0x01 : 0x00
        guard let resp = requestLong(on: managed, devIdx: slot, featureIdx: featureIndex, function: fn),
              resp.count >= 7, resp[2] != 0xFF, resp[2] != 0x8F else {
            return nil
        }
        return Self.decodeBatteryBroadcast(featureId: featureId, bytes: resp, supportsSoC: supportsSoC)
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

    private func getFeatureIndex(on managed: ManagedHIDDevice, devIdx: UInt8, featureId: UInt16) -> UInt8? {
        let hi = UInt8((featureId >> 8) & 0xFF)
        let lo = UInt8(featureId & 0xFF)
        guard let resp = requestLong(on: managed, devIdx: devIdx, featureIdx: 0x00, function: 0x00, params: [hi, lo]),
              resp.count >= 5, resp[2] != 0xFF, resp[2] != 0x8F, resp[4] != 0x00 else {
            return nil
        }
        return resp[4]
    }

    private func getDeviceNameAndKind(on managed: ManagedHIDDevice, devIdx: UInt8) -> (String?, DeviceKind) {
        guard let feat = getFeatureIndex(on: managed, devIdx: devIdx, featureId: Self.featureDeviceNameType) else {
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
        case 1: return .recharging
        case 2: return .slowRecharge
        case 3: return .full
        case 4, 5, 6, 7: return .error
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

    static func decodeBatteryBroadcast(featureId: UInt16, bytes: [UInt8], supportsSoC: Bool = true) -> (Int, ChargingState)? {
        guard bytes.count >= 7 else { return nil }
        switch featureId {
        case featureUnifiedBattery:
            let rawSoc = Int(bytes[4])
            let levelMask = bytes[5]
            let soc: Int
            if supportsSoC && rawSoc > 0 && rawSoc <= 100 {
                soc = rawSoc
            } else if !supportsSoC, let approx = approximateUnifiedLevel(levelMask) {
                soc = approx
            } else if rawSoc == 0, (levelMask & 0x0E) != 0, let approx = approximateUnifiedLevel(levelMask) {
                // Non-critical level with 0 SoC indicates coarse-level-only reporting
                soc = approx
            } else if rawSoc <= 100 {
                soc = rawSoc
            } else {
                return nil
            }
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
}
