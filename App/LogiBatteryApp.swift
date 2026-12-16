import AppKit
import Foundation
import UserNotifications
import WidgetKit

@main
final class LogiBatteryAppMain {
    static func main() {
        // Ephemeral isolated banner subprocess: shows glass HUD + chime and exits cleanly,
        // keeping Metal GPU and CoreAudio completely out of the long-lived menu bar daemon.
        let args = CommandLine.arguments
        if args.count >= 3 && args[1] == "--banner" {
            BatteryBannerController.runStandaloneBannerMode(base64Payload: args[2])
            return
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSMenuDelegate {
    private enum HeartbeatMode: Equatable {
        case off(reason: String)
        case charging        // 60s fallback while plugged in & charging
        case activeWireless  // 15m fallback while active on wireless

        var interval: TimeInterval? {
            switch self {
            case .off: return nil
            case .charging: return 60
            case .activeWireless: return 900
            }
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let statusFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

    private var statusItem: NSStatusItem!
    private var mainMenu: NSMenu!
    private var dynamicDeviceItems: [NSMenuItem] = []
    private var thresholdItems: [Int: NSMenuItem] = [:]
    private var fullChargeNotifyItem: NSMenuItem!
    private var showBothItem: NSMenuItem!
    private var showIconOnlyItem: NSMenuItem!
    private var launchAtLoginItem: NSMenuItem!

    private var symbolImageCache: [String: NSImage] = [:]
    private var lastStatusRenderKey: String = ""

    private var hidController: HIDPPController?
    private var heartbeatTimer: Timer?
    private var currentHeartbeatMode: HeartbeatMode = .off(reason: "init")
    private var instanceLockFD: Int32 = -1

    // Zero-permission sleep wake detection (active ONLY while >=1 wireless device is sleeping)
    private var sleepMouseEventMonitor: Any?
    private var sleepKeyboardCheckTimer: Timer?
    private var sleepBaselineEnqueueCount: UInt64 = 0
    private var sleepWatchedProductIds: Set<Int> = []
    private var lastSleepInputCheckAt: CFAbsoluteTime = 0
    private var sleepWakeProbeInFlight = false
    private var sleepWakeCooldownUntil: CFAbsoluteTime = 0
    private var sleepWakeRetryStep: Int = 0

    private var currentSnapshot: BatterySnapshot = SharedBatteryStore.load()
        ?? BatterySnapshot(devices: [], receiverConnected: false, lastPollAt: .distantPast)
    private var lastSyncLabel: String = "事件驱动"
    private var notifiedLowBatteryDeviceKeys: Set<String> = []
    private var activelyChargingDeviceKeys: Set<String> = []
    private var notifiedFullChargeDeviceKeys: Set<String> = []

    // Preferences keys
    private let prefThresholdKey = "lowBatteryThreshold"
    private let prefFullChargeNotifyKey = "notifyOnFullCharge"
    private let prefShowPercentKey = "showMenuBarPercentage"

    private let launchAgentLabel = "local.logibattery.app"
    private var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }

    private var lowBatteryThreshold: Int {
        get {
            if UserDefaults.standard.object(forKey: prefThresholdKey) == nil {
                return 20
            }
            return UserDefaults.standard.integer(forKey: prefThresholdKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: prefThresholdKey)
            notifiedLowBatteryDeviceKeys.removeAll()
            updateMenuPreferenceStates()
            updateStatusItemAppearance()
        }
    }

    private var notifyOnFullCharge: Bool {
        get {
            if UserDefaults.standard.object(forKey: prefFullChargeNotifyKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: prefFullChargeNotifyKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: prefFullChargeNotifyKey)
            updateMenuPreferenceStates()
        }
    }

    private var showMenuBarPercentage: Bool {
        get {
            if UserDefaults.standard.object(forKey: prefShowPercentKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: prefShowPercentKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: prefShowPercentKey)
            updateStatusItemAppearance()
            updateMenuPreferenceStates()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Atomic kernel-managed single-instance lock (unaffected by ephemeral --banner subprocesses)
        guard acquireSingleInstanceLock() else {
            NSApp.terminate(nil)
            return
        }

        setupNotifications()
        setupStatusItemAndMenu()
        setupObservers()

        // Start unified single-IOHIDManager HID++ 2.0 event-stream controller
        let controller = HIDPPController(initialDevices: currentSnapshot.devices) { [weak self] event in
            self?.handleControllerEvent(event)
        }
        self.hidController = controller
        controller.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        hidController?.stop()
        heartbeatTimer?.invalidate()
        teardownSleepWakeMonitor()
        CFNotificationCenterRemoveEveryObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque()
        )
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if instanceLockFD >= 0 {
            close(instanceLockFD)
            instanceLockFD = -1
        }
    }

    private func acquireSingleInstanceLock() -> Bool {
        let cachesDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
        try? FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        let lockPath = cachesDir.appendingPathComponent("local.logibattery.daemon.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return true }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        instanceLockFD = fd
        return true
    }

    // MARK: - Setup (Built Once, Zero-Churn Updates)

    private func setupNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func setupStatusItemAndMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self

        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "立即刷新", action: #selector(menuRefreshClicked), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        // Low-battery alert submenu
        let alertRoot = NSMenuItem(title: "低电量提醒", action: nil, keyEquivalent: "")
        let alertMenu = NSMenu()
        for threshold in [20, 15, 10, 0] {
            let label = threshold == 0 ? "关闭提醒" : "低于 \(threshold)% 时提醒"
            let item = NSMenuItem(title: label, action: #selector(selectThreshold(_:)), keyEquivalent: "")
            item.tag = threshold
            item.target = self
            alertMenu.addItem(item)
            thresholdItems[threshold] = item
        }
        alertMenu.addItem(.separator())
        let testNotify = NSMenuItem(title: "发送测试提醒", action: #selector(sendTestNotification), keyEquivalent: "")
        testNotify.target = self
        alertMenu.addItem(testNotify)
        alertRoot.submenu = alertMenu
        menu.addItem(alertRoot)

        // Full-charge alert toggle
        fullChargeNotifyItem = NSMenuItem(title: "充满电提醒", action: #selector(toggleFullChargeNotify), keyEquivalent: "")
        fullChargeNotifyItem.target = self
        menu.addItem(fullChargeNotifyItem)

        // Menu bar display style submenu
        let displayRoot = NSMenuItem(title: "菜单栏显示", action: nil, keyEquivalent: "")
        let displayMenu = NSMenu()
        showBothItem = NSMenuItem(title: "图标 + 电量百分比", action: #selector(setShowPercentOn), keyEquivalent: "")
        showBothItem.target = self
        displayMenu.addItem(showBothItem)
        showIconOnlyItem = NSMenuItem(title: "仅显示图标", action: #selector(setShowPercentOff), keyEquivalent: "")
        showIconOnlyItem.target = self
        displayMenu.addItem(showIconOnlyItem)
        displayRoot.submenu = displayMenu
        menu.addItem(displayRoot)

        // Launch at login toggle
        launchAtLoginItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchAtLoginItem.target = self
        menu.addItem(launchAtLoginItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 LogiBattery", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        self.mainMenu = menu
        statusItem.menu = menu

        updateMenuPreferenceStates()
        updateDynamicDeviceMenuItems()
        updateStatusItemAppearance()
    }

    private func setupObservers() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            observer,
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                let delegate = Unmanaged<AppDelegate>.fromOpaque(observer).takeUnretainedValue()
                delegate.handleWidgetRefreshRequest()
            },
            SharedBatteryStore.darwinRefreshNotification,
            nil,
            .deliverImmediately
        )
    }

    @objc private func handleSystemWake() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.hidController?.requestRefresh(reason: "wake", fullDiscovery: false, forceWidgetReload: false)
        }
    }

    @objc private func handleWidgetRefreshRequest() {
        hidController?.requestRefresh(reason: "widgetTap", fullDiscovery: false, forceWidgetReload: true)
    }

    // MARK: - Unified Event Handling

    private func handleControllerEvent(_ event: HIDPPControllerEvent) {
        switch event {
        case let .snapshotUpdated(snapshot, syncLabel, forceWidgetReload, _):
            commitSnapshot(snapshot, syncLabel: syncLabel, forceWidgetReload: forceWidgetReload)

        case let .batteryBroadcast(productId, slot, percentage, chargingState):
            applyDirectBatteryBroadcast(
                productId: productId,
                slot: slot,
                percentage: percentage,
                chargingState: chargingState
            )

        case let .deviceEnteredSleep(productId, slot):
            applySleepTransition(productId: productId, slot: slot)
        }
    }

    private func applyDirectBatteryBroadcast(
        productId: Int,
        slot: UInt8,
        percentage: Int,
        chargingState: ChargingState
    ) {
        guard let idx = currentSnapshot.devices.firstIndex(where: { $0.productId == productId && $0.slot == slot }) else {
            hidController?.requestRefresh(reason: "broadcastNewDevice", fullDiscovery: true, forceWidgetReload: false)
            return
        }

        var updatedDevices = currentSnapshot.devices
        let old = updatedDevices[idx]
        updatedDevices[idx] = MouseBatteryDevice(
            id: old.id,
            name: old.name,
            deviceKind: old.deviceKind,
            percentage: percentage,
            chargingState: chargingState,
            isWired: old.isWired,
            isSleeping: false,
            productId: old.productId,
            slot: old.slot,
            updatedAt: Date()
        )
        let newSnapshot = BatterySnapshot(devices: updatedDevices, receiverConnected: true, lastPollAt: Date())
        commitSnapshot(newSnapshot, syncLabel: "硬件推送", forceWidgetReload: false)
    }

    private func applySleepTransition(productId: Int, slot: UInt8) {
        guard let idx = currentSnapshot.devices.firstIndex(where: { $0.productId == productId && $0.slot == slot && !$0.isWired }) else {
            return
        }
        var updatedDevices = currentSnapshot.devices
        let old = updatedDevices[idx]
        guard !old.isSleeping else { return }

        updatedDevices[idx] = MouseBatteryDevice(
            id: old.id,
            name: old.name,
            deviceKind: old.deviceKind,
            percentage: old.percentage,
            chargingState: .discharging,
            isWired: false,
            isSleeping: true,
            productId: old.productId,
            slot: old.slot,
            updatedAt: old.updatedAt
        )
        let newSnapshot = BatterySnapshot(
            devices: updatedDevices,
            receiverConnected: currentSnapshot.receiverConnected,
            lastPollAt: Date()
        )
        commitSnapshot(newSnapshot, syncLabel: "休眠零轮询", forceWidgetReload: false)
    }

    private func commitSnapshot(_ newSnapshot: BatterySnapshot, syncLabel: String, forceWidgetReload: Bool) {
        let previousDevices = currentSnapshot.devices
        let meaningfulChange: Bool = {
            guard newSnapshot.devices.count == previousDevices.count else { return true }
            for (a, b) in zip(newSnapshot.devices, previousDevices) {
                if a.name != b.name || a.percentage != b.percentage ||
                    a.chargingState != b.chargingState || a.isWired != b.isWired ||
                    a.isSleeping != b.isSleeping || a.deviceKind != b.deviceKind {
                    return true
                }
            }
            return false
        }()

        let wasInputWakeProbe = sleepWakeProbeInFlight
        sleepWakeProbeInFlight = false

        currentSnapshot = newSnapshot
        lastSyncLabel = syncLabel

        SharedBatteryStore.save(newSnapshot)
        if meaningfulChange || forceWidgetReload {
            WidgetCenter.shared.reloadAllTimelines()
        }

        updateStatusItemAppearance()
        rescheduleAdaptiveHeartbeat(for: newSnapshot)
        rescheduleSleepWakeMonitor(for: newSnapshot, afterInputWakeProbe: wasInputWakeProbe)
        updateDynamicDeviceMenuItems()
        evaluateBatteryNotifications(for: newSnapshot)
    }

    // MARK: - Adaptive Heartbeat (0-Poll While Sleeping)

    private func rescheduleAdaptiveHeartbeat(for snapshot: BatterySnapshot) {
        let desiredMode: HeartbeatMode
        if !snapshot.receiverConnected || snapshot.devices.isEmpty {
            desiredMode = .off(reason: "未连接")
        } else if snapshot.devices.allSatisfy({ $0.isSleeping }) {
            desiredMode = .off(reason: "休眠零轮询")
        } else if snapshot.devices.contains(where: { $0.chargingState.isCharging }) {
            desiredMode = .charging
        } else {
            desiredMode = .activeWireless
        }

        guard desiredMode != currentHeartbeatMode else { return }
        currentHeartbeatMode = desiredMode

        heartbeatTimer?.invalidate()
        heartbeatTimer = nil

        guard let interval = desiredMode.interval else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            // Single cached 20-byte packet (~6-10ms), no USB re-enumeration
            self?.hidController?.requestRefresh(reason: "heartbeat", fullDiscovery: false, forceWidgetReload: false)
        }
        timer.tolerance = interval >= 600 ? 60 : 5
        heartbeatTimer = timer
    }

    // MARK: - Zero-Permission Sleep Wake Monitor (0 USB Packets While Asleep)

    private func rescheduleSleepWakeMonitor(for snapshot: BatterySnapshot, afterInputWakeProbe: Bool) {
        let sleepingWireless = snapshot.devices.filter { $0.isSleeping && !$0.isWired }
        guard snapshot.receiverConnected, !sleepingWireless.isEmpty else {
            teardownSleepWakeMonitor()
            sleepWatchedProductIds.removeAll()
            sleepWakeCooldownUntil = 0
            sleepWakeRetryStep = 0
            return
        }

        if afterInputWakeProbe {
            let backoffs: [TimeInterval] = [2.0, 10.0, 30.0]
            let delay = backoffs[min(sleepWakeRetryStep, backoffs.count - 1)]
            sleepWakeRetryStep += 1
            sleepWakeCooldownUntil = CFAbsoluteTimeGetCurrent() + delay
        } else {
            sleepWakeRetryStep = 0
        }

        let pids = Set(sleepingWireless.map(\.productId))
        if pids != sleepWatchedProductIds || sleepMouseEventMonitor == nil || afterInputWakeProbe {
            sleepWatchedProductIds = pids
            sleepBaselineEnqueueCount = HIDPPController.readLogitechHIDEnqueueCount(forProductIds: pids)
        }

        if sleepMouseEventMonitor == nil {
            sleepMouseEventMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
            ) { [weak self] _ in
                self?.handlePotentialSleepWakeActivity()
            }
        }

        let hasSleepingKeyboard = sleepingWireless.contains(where: { $0.deviceKind == .keyboard })
        if hasSleepingKeyboard {
            if sleepKeyboardCheckTimer == nil {
                let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                    self?.handlePotentialSleepWakeActivity()
                }
                timer.tolerance = 1.0
                sleepKeyboardCheckTimer = timer
            }
        } else {
            sleepKeyboardCheckTimer?.invalidate()
            sleepKeyboardCheckTimer = nil
        }
    }

    private func teardownSleepWakeMonitor() {
        if let monitor = sleepMouseEventMonitor {
            NSEvent.removeMonitor(monitor)
            sleepMouseEventMonitor = nil
        }
        sleepKeyboardCheckTimer?.invalidate()
        sleepKeyboardCheckTimer = nil
    }

    private func handlePotentialSleepWakeActivity() {
        guard !sleepWakeProbeInFlight, !sleepWatchedProductIds.isEmpty else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now >= sleepWakeCooldownUntil, (now - lastSleepInputCheckAt) >= 0.8 else { return }
        lastSleepInputCheckAt = now

        let currentCount = HIDPPController.readLogitechHIDEnqueueCount(forProductIds: sleepWatchedProductIds)
        guard currentCount > sleepBaselineEnqueueCount else { return }

        sleepBaselineEnqueueCount = currentCount
        sleepWakeProbeInFlight = true
        teardownSleepWakeMonitor()
        // Allow 150ms for the peripheral's HID++ responder to settle after RF wake-up
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.hidController?.requestRefresh(reason: "inputWake", fullDiscovery: false, forceWidgetReload: false)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === mainMenu else { return }
        let hasSleeping = currentSnapshot.devices.contains(where: \.isSleeping)
        let isStale = Date().timeIntervalSince(currentSnapshot.lastPollAt) >= 60
        if currentSnapshot.devices.isEmpty || hasSleeping || isStale {
            hidController?.requestRefresh(
                reason: "menuOpen",
                fullDiscovery: currentSnapshot.devices.isEmpty,
                forceWidgetReload: false
            )
        }
    }

    // MARK: - Cached Dynamic Menu Bar Rendering

    private func cachedSymbolImage(name: String, tintKey: String, tintColor: NSColor?) -> NSImage? {
        let cacheKey = "\(name)|\(tintKey)"
        if let cached = symbolImageCache[cacheKey] {
            return cached
        }
        let baseCfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let img: NSImage?
        if let tint = tintColor {
            let coloredCfg = baseCfg.applying(.init(paletteColors: [tint]))
            img = NSImage(systemSymbolName: name, accessibilityDescription: "LogiBattery")?.withSymbolConfiguration(coloredCfg)
            img?.isTemplate = false
        } else {
            img = NSImage(systemSymbolName: name, accessibilityDescription: "LogiBattery")?.withSymbolConfiguration(baseCfg)
            img?.isTemplate = true
        }
        if let img = img {
            symbolImageCache[cacheKey] = img
        }
        return img
    }

    private func updateStatusItemAppearance() {
        guard let button = statusItem?.button else { return }

        let device = currentSnapshot.primaryDevice
        let symbolName: String
        let tintKey: String
        let tintColor: NSColor?
        let percentText: String

        if let dev = device {
            if dev.chargingState.isCharging {
                symbolName = "bolt.fill"
                tintKey = "green"
                tintColor = .systemGreen
            } else if dev.isSleeping {
                symbolName = dev.deviceKind.sfSymbolName(sleeping: true)
                tintKey = "template"
                tintColor = nil
            } else if lowBatteryThreshold > 0 && dev.percentage <= lowBatteryThreshold {
                symbolName = dev.deviceKind.sfSymbolName(sleeping: false)
                tintKey = dev.percentage <= 10 ? "red" : "orange"
                tintColor = dev.percentage <= 10 ? .systemRed : .systemOrange
            } else {
                symbolName = dev.deviceKind.sfSymbolName(sleeping: false)
                tintKey = "template"
                tintColor = nil
            }
            percentText = " \(dev.percentage)%"
        } else {
            symbolName = "computermouse"
            tintKey = "template"
            tintColor = nil
            percentText = " --"
        }

        let renderKey = "\(symbolName)|\(tintKey)|\(showMenuBarPercentage)|\(percentText)|\(device?.isSleeping ?? false)|\(device?.chargingState.rawValue ?? "")|\(device?.isWired ?? false)|\(currentSnapshot.devices.count)"
        if renderKey == lastStatusRenderKey {
            return
        }
        lastStatusRenderKey = renderKey

        button.image = cachedSymbolImage(name: symbolName, tintKey: tintKey, tintColor: tintColor)
        button.imagePosition = showMenuBarPercentage ? .imageLeading : .imageOnly

        if showMenuBarPercentage {
            var attrs: [NSAttributedString.Key: Any] = [.font: Self.statusFont]
            if let dev = device, !dev.isSleeping, !dev.chargingState.isCharging, lowBatteryThreshold > 0, dev.percentage <= lowBatteryThreshold {
                attrs[.foregroundColor] = dev.percentage <= 10 ? NSColor.systemRed : NSColor.systemOrange
            }
            button.attributedTitle = NSAttributedString(string: percentText, attributes: attrs)
        } else {
            button.title = ""
        }

        if currentSnapshot.devices.count > 1 {
            let summary = currentSnapshot.devices.map { "\($0.shortName): \($0.percentage)%" }.joined(separator: " | ")
            button.toolTip = summary
        } else if let dev = device {
            button.toolTip = "\(dev.name) · \(dev.percentage)% (\(dev.statusDescription))"
        } else {
            button.toolTip = "LogiBattery · 未检测到罗技设备"
        }
    }

    // MARK: - Zero-Churn In-Place Menu Updates (Multi-Device Aware)

    private func updateDynamicDeviceMenuItems() {
        guard let menu = mainMenu else { return }

        // Build target header lines
        var lines: [String] = []
        if currentSnapshot.devices.isEmpty {
            lines.append("未检测到罗技 HID++ 设备")
        } else if currentSnapshot.devices.count == 1, let dev = currentSnapshot.devices.first {
            let bolt = dev.chargingState.isCharging ? " ⚡" : ""
            lines.append(dev.name)
            lines.append("电量：\(dev.percentage)%\(bolt) · \(dev.statusDescription)")
            lines.append("上次同步：\(Self.timeFormatter.string(from: dev.updatedAt))（\(lastSyncLabel)）")
        } else {
            for dev in currentSnapshot.devices {
                let bolt = dev.chargingState.isCharging ? " ⚡" : ""
                lines.append("\(dev.shortName) · \(dev.percentage)%\(bolt)（\(dev.statusDescription)）")
            }
            let latest = currentSnapshot.devices.map(\.updatedAt).max() ?? currentSnapshot.lastPollAt
            lines.append("上次同步：\(Self.timeFormatter.string(from: latest))（\(lastSyncLabel)）")
        }

        // Fast path: mutate titles in place when line count hasn't changed (zero NSMenuItem allocations)
        if lines.count == dynamicDeviceItems.count {
            for (item, title) in zip(dynamicDeviceItems, lines) {
                if item.title != title {
                    item.title = title
                }
            }
            return
        }

        // Line count changed: swap only the top header items
        for item in dynamicDeviceItems {
            menu.removeItem(item)
        }
        dynamicDeviceItems.removeAll(keepingCapacity: true)

        for (index, title) in lines.enumerated() {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.insertItem(item, at: index)
            dynamicDeviceItems.append(item)
        }
    }

    private func updateMenuPreferenceStates() {
        for (threshold, item) in thresholdItems {
            item.state = (lowBatteryThreshold == threshold) ? .on : .off
        }
        fullChargeNotifyItem?.state = notifyOnFullCharge ? .on : .off
        showBothItem?.state = showMenuBarPercentage ? .on : .off
        showIconOnlyItem?.state = showMenuBarPercentage ? .off : .on
        launchAtLoginItem?.state = isLaunchAtLoginEnabled() ? .on : .off
    }

    @objc private func menuRefreshClicked() {
        hidController?.requestRefresh(reason: "manual", fullDiscovery: false, forceWidgetReload: true)
    }

    @objc private func selectThreshold(_ sender: NSMenuItem) {
        lowBatteryThreshold = sender.tag
    }

    @objc private func toggleFullChargeNotify() {
        notifyOnFullCharge.toggle()
    }

    @objc private func setShowPercentOn() {
        showMenuBarPercentage = true
    }

    @objc private func setShowPercentOff() {
        showMenuBarPercentage = false
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - Per-Device Low-Battery & Full-Charge Notifications (Isolated Banner Subprocess Fallback)

    /// Stable key across wired (USB-C) and wireless (receiver) transports for the same physical device.
    private func deviceNotificationKey(for dev: MouseBatteryDevice) -> String {
        let normalized = dev.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? dev.id : normalized
    }

    private func evaluateBatteryNotifications(for snapshot: BatterySnapshot) {
        let threshold = lowBatteryThreshold

        for dev in snapshot.devices {
            let key = deviceNotificationKey(for: dev)

            // 1. Full-charge transition tracking (only fires after actively charging in this cycle)
            let reachedFullCharge = dev.chargingState == .full
                || (dev.isWired && dev.percentage >= 100 && !dev.chargingState.isCharging && dev.chargingState != .error)
            if dev.chargingState.isCharging {
                activelyChargingDeviceKeys.insert(key)
                if dev.percentage <= 95 {
                    notifiedFullChargeDeviceKeys.remove(key)
                }
            } else if reachedFullCharge {
                if notifyOnFullCharge,
                   activelyChargingDeviceKeys.contains(key),
                   !notifiedFullChargeDeviceKeys.contains(key) {
                    notifiedFullChargeDeviceKeys.insert(key)
                    activelyChargingDeviceKeys.remove(key)
                    postNotification(
                        title: "\(dev.shortName) 已充满电",
                        body: "当前电量 \(dev.percentage)%，可以拔掉充电线换回无线接收器了。",
                        percentage: dev.percentage,
                        isLow: false,
                        symbolName: dev.deviceKind.sfSymbolName(sleeping: false)
                    )
                }
            } else if !dev.chargingState.isPluggedIn && !dev.isWired {
                activelyChargingDeviceKeys.remove(key)
                notifiedFullChargeDeviceKeys.remove(key)
            }

            // 2. Low-battery alert tracking
            guard threshold > 0 else { continue }
            if dev.chargingState.isPluggedIn || dev.percentage > threshold + 5 {
                notifiedLowBatteryDeviceKeys.remove(key)
                continue
            }
            guard !dev.isSleeping, dev.percentage <= threshold, !notifiedLowBatteryDeviceKeys.contains(key) else {
                continue
            }
            notifiedLowBatteryDeviceKeys.insert(key)
            postNotification(
                title: "\(dev.shortName) 电量低",
                body: "当前剩余电量 \(dev.percentage)%，请记得及时充电。",
                percentage: dev.percentage,
                isLow: true,
                symbolName: dev.deviceKind.sfSymbolName(sleeping: false)
            )
        }
    }

    @objc private func sendTestNotification() {
        let dev = currentSnapshot.primaryDevice
        let name = dev?.shortName ?? "PRO X SUPERLIGHT 2 SE"
        let pct = dev?.percentage ?? 92
        let symbol = dev?.deviceKind.sfSymbolName(sleeping: false) ?? "computermouse.fill"
        let thresholdText = lowBatteryThreshold > 0 ? "≤ \(lowBatteryThreshold)%" : "当前已关闭"
        postNotification(
            title: "\(name) 电量提醒测试",
            body: "当前设备电量 \(pct)%，低电量提醒（\(thresholdText)）已正常工作。",
            percentage: pct,
            isLow: lowBatteryThreshold > 0 && pct <= lowBatteryThreshold,
            symbolName: symbol
        )
    }

    private func postNotification(title: String, body: String, percentage: Int, isLow: Bool, symbolName: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .authorized {
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                center.add(req) { error in
                    if error != nil {
                        BatteryBannerController.shared.showInIsolatedProcess(
                            title: title, body: body, percentage: percentage, isLow: isLow, symbolName: symbolName
                        )
                    }
                }
            } else {
                BatteryBannerController.shared.showInIsolatedProcess(
                    title: title, body: body, percentage: percentage, isLow: isLow, symbolName: symbolName
                )
            }
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    // MARK: - Launch at Login (User LaunchAgent)

    private func isLaunchAtLoginEnabled() -> Bool {
        FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    @objc private func toggleLaunchAtLogin() {
        if isLaunchAtLoginEnabled() {
            try? FileManager.default.removeItem(at: launchAgentURL)
        } else {
            let execPath = Bundle.main.executablePath ?? "/Applications/LogiBattery.app/Contents/MacOS/LogiBattery"
            let plist: [String: Any] = [
                "Label": launchAgentLabel,
                "ProgramArguments": [execPath],
                "RunAtLoad": true,
                "KeepAlive": false,
                "ProcessType": "Interactive"
            ]
            let dir = launchAgentURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: launchAgentURL, options: .atomic)
            }
        }
        updateMenuPreferenceStates()
    }
}
