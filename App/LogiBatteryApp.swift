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
    private var alerts = BatteryAlerts()
    private let runtime = RuntimeEstimator()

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
            alerts.resetLow()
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

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(handleSystemSleep), name: NSWorkspace.willSleepNotification, object: nil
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

    @objc private func handleSystemSleep() { runtime.interrupt() }

    @objc private func handleSystemWake() {
        runtime.interrupt()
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
        }
    }

    private func commitSnapshot(_ snapshot: BatterySnapshot, syncLabel: String, forceWidgetReload: Bool) {
        var newSnapshot = snapshot
        runtime.update(&newSnapshot.devices)
        let previousDevices = currentSnapshot.devices
        let meaningfulChange: Bool = {
            guard newSnapshot.devices.count == previousDevices.count else { return true }
            for (a, b) in zip(newSnapshot.devices, previousDevices) {
                if a.name != b.name || a.percentage != b.percentage ||
                    a.chargingState != b.chargingState || a.isWired != b.isWired ||
                    a.isSleeping != b.isSleeping || a.deviceKind != b.deviceKind ||
                    a.statusDescription != b.statusDescription || a.percentageText != b.percentageText ||
                    a.estimatedHours != b.estimatedHours {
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
        rescheduleSleepWakeMonitor(for: newSnapshot, afterInputWakeProbe: wasInputWakeProbe)
        updateDynamicDeviceMenuItems()
        evaluateBatteryNotifications(for: newSnapshot)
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
        let isStale = currentSnapshot.devices.contains { !$0.isSleeping && Date().timeIntervalSince($0.updatedAt) >= 60 }
        if currentSnapshot.devices.isEmpty || isStale {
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
            if dev.hasChargingError {
                symbolName = "exclamationmark.triangle.fill"
                tintKey = "red"
                tintColor = .systemRed
            } else if dev.isActivelyCharging {
                symbolName = "bolt.fill"
                tintKey = "green"
                tintColor = .systemGreen
            } else if dev.isUnavailable {
                symbolName = dev.deviceKind.sfSymbolName(sleeping: true)
                tintKey = "template"
                tintColor = nil
            } else if dev.isOnBattery && lowBatteryThreshold > 0 && dev.percentage <= lowBatteryThreshold {
                symbolName = dev.deviceKind.sfSymbolName(sleeping: false)
                tintKey = dev.percentage <= 10 ? "red" : "orange"
                tintColor = dev.percentage <= 10 ? .systemRed : .systemOrange
            } else {
                symbolName = dev.deviceKind.sfSymbolName(sleeping: false)
                tintKey = "template"
                tintColor = nil
            }
            percentText = " \(dev.percentageText)"
        } else {
            symbolName = "computermouse"
            tintKey = "template"
            tintColor = nil
            percentText = " --"
        }

        let renderKey = "\(symbolName)|\(tintKey)|\(showMenuBarPercentage)|\(percentText)|\(device?.isSleeping ?? false)|\(device?.chargingState.rawValue ?? "")|\(device?.isWired ?? false)|\(device?.statusDescription ?? "")|\(currentSnapshot.devices.count)"
        if renderKey == lastStatusRenderKey {
            return
        }
        lastStatusRenderKey = renderKey

        button.image = cachedSymbolImage(name: symbolName, tintKey: tintKey, tintColor: tintColor)
        button.imagePosition = showMenuBarPercentage ? .imageLeading : .imageOnly

        if showMenuBarPercentage {
            var attrs: [NSAttributedString.Key: Any] = [.font: Self.statusFont]
            if let dev = device, dev.isOnBattery, lowBatteryThreshold > 0, dev.percentage <= lowBatteryThreshold {
                attrs[.foregroundColor] = dev.percentage <= 10 ? NSColor.systemRed : NSColor.systemOrange
            }
            button.attributedTitle = NSAttributedString(string: percentText, attributes: attrs)
        } else {
            button.title = ""
        }

        if currentSnapshot.devices.count > 1 {
            let summary = currentSnapshot.devices.map { "\($0.shortName): \($0.percentageText)" }.joined(separator: " | ")
            button.toolTip = summary
        } else if let dev = device {
            button.toolTip = "\(dev.name) · \(dev.percentageText) (\(dev.statusDescription))"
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
            let bolt = dev.isActivelyCharging ? " ⚡" : ""
            lines.append(dev.name)
            lines.append("电量：\(dev.percentageText)\(bolt) · \(dev.statusDescription)")
            if let remaining = dev.runtimeText { lines.append(remaining) }
            lines.append("上次同步：\(Self.timeFormatter.string(from: dev.updatedAt))（\(lastSyncLabel)）")
        } else {
            for dev in currentSnapshot.devices {
                let bolt = dev.isActivelyCharging ? " ⚡" : ""
                lines.append("\(dev.shortName) · \(dev.percentageText)\(bolt)（\(dev.statusDescription)）")
                if let remaining = dev.runtimeText { lines.append(remaining) }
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

    private func evaluateBatteryNotifications(for snapshot: BatterySnapshot) {
        let events = alerts.evaluate(snapshot.devices, threshold: lowBatteryThreshold, notifyFull: notifyOnFullCharge)
        for (dev, kind) in events {
            let title: String
            let body: String
            switch kind {
            case .full:
                title = "\(dev.shortName) 已充满电"
                body = dev.isWired ? "当前电量 \(dev.percentageText)，可以拔掉充电线了。" : "当前电量 \(dev.percentageText)。"
            case .low:
                title = "\(dev.shortName) 电量低"
                body = "当前剩余电量 \(dev.percentageText)，请记得及时充电。"
            case .error:
                title = "\(dev.shortName) 充电异常"
                body = "设备报告充电异常，请检查充电线和电源连接。"
            }
            postNotification(title: title, body: body, percentage: dev.percentage, isLow: kind != .full,
                             symbolName: kind == .error ? "exclamationmark.triangle.fill" : dev.deviceKind.sfSymbolName(sleeping: false))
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
