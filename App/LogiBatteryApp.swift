import AppKit
import Foundation
import UserNotifications
import WidgetKit

@main
final class LogiBatteryAppMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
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

    private var statusItem: NSStatusItem!
    private var watcher: LogitechHardwareWatcher?
    private var heartbeatTimer: Timer?
    private var currentHeartbeatMode: HeartbeatMode = .off(reason: "init")
    private let pollQueue = DispatchQueue(label: "local.logibattery.poll", qos: .utility)

    private var currentSnapshot: BatterySnapshot = SharedBatteryStore.load()
        ?? BatterySnapshot(devices: [], receiverConnected: false, lastPollAt: .distantPast)
    private var isPolling = false
    private var lastPollCompletedAt: CFAbsoluteTime = 0
    private var lastSyncLabel: String = "事件驱动"
    private var notifiedLowBatteryCycle = false

    // Preferences keys
    private let prefThresholdKey = "lowBatteryThreshold"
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
            notifiedLowBatteryCycle = false
            rebuildMenu()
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
            rebuildMenu()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let running = NSRunningApplication.runningApplications(
            withBundleIdentifier: Bundle.main.bundleIdentifier ?? "local.logibattery.app"
        )
        if running.count > 1 {
            NSApp.terminate(nil)
            return
        }

        setupNotifications()
        setupStatusItem()
        setupObservers()

        // Start Hardware SSE Event-Stream Adapter (0% idle CPU)
        let hwWatcher = LogitechHardwareWatcher { [weak self] event in
            self?.handleHardwareEvent(event)
        }
        hwWatcher.start()
        self.watcher = hwWatcher

        // Single initial snapshot poll on launch (also enables Wireless Notifications on receiver)
        triggerPoll(reason: "launch", force: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        watcher?.stop()
        heartbeatTimer?.invalidate()
        CFNotificationCenterRemoveEveryObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque()
        )
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    // MARK: - Setup

    private func setupNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusItemAppearance()
        rebuildMenu()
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
            self?.triggerPoll(reason: "wake", force: true)
        }
    }

    @objc private func handleWidgetRefreshRequest() {
        triggerPoll(reason: "widgetTap", force: true)
    }

    // MARK: - Hardware SSE Event Handling

    private func handleHardwareEvent(_ event: HardwareStreamEvent) {
        switch event {
        case .topologyChanged:
            // Skip duplicate startup matching callback if we just polled on launch
            if CFAbsoluteTimeGetCurrent() - lastPollCompletedAt < 2.0 {
                return
            }
            triggerPoll(reason: "usbChange", force: true)

        case let .wirelessLinkChanged(productId, slot, isConnected):
            if isConnected {
                // Mouse woke up from sleep — fetch fresh battery snapshot
                triggerPoll(reason: "linkWake", force: true)
            } else {
                // Receiver pushed link-down (mouse entered sleep) — update directly & stop timer (0 polling!)
                applySleepTransition(productId: productId, slot: slot)
            }

        case let .batteryBroadcast(productId, slot, percentage, chargingState):
            // Pure hardware SSE battery broadcast — zero outgoing USB traffic!
            applyDirectBatteryBroadcast(
                productId: productId,
                slot: slot,
                percentage: percentage,
                chargingState: chargingState
            )

        case .unsolicitedActivity:
            triggerPoll(reason: "hardwareEvent", force: false)
        }
    }

    private func applyDirectBatteryBroadcast(
        productId: Int,
        slot: UInt8,
        percentage: Int,
        chargingState: ChargingState
    ) {
        guard let idx = currentSnapshot.devices.firstIndex(where: { $0.productId == productId && $0.slot == slot }) else {
            triggerPoll(reason: "broadcastNewDevice", force: true)
            return
        }

        var updatedDevices = currentSnapshot.devices
        let old = updatedDevices[idx]
        let updated = MouseBatteryDevice(
            id: old.id,
            name: old.name,
            percentage: percentage,
            chargingState: chargingState,
            isWired: old.isWired,
            isSleeping: false,
            productId: old.productId,
            slot: old.slot,
            updatedAt: Date()
        )
        updatedDevices[idx] = updated

        let newSnapshot = BatterySnapshot(
            devices: updatedDevices,
            receiverConnected: true,
            lastPollAt: Date()
        )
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

    // MARK: - Snapshot Polling & Adaptive Heartbeat

    private func triggerPoll(reason: String, force: Bool) {
        pollQueue.async { [weak self] in
            guard let self = self, !self.isPolling else { return }
            if !force && (CFAbsoluteTimeGetCurrent() - self.lastPollCompletedAt) < 3.0 {
                return
            }
            self.isPolling = true
            self.watcher?.suppressNotifications(for: 2.0)
            defer {
                self.lastPollCompletedAt = CFAbsoluteTimeGetCurrent()
                self.watcher?.suppressNotifications(for: 1.5)
                self.isPolling = false
            }

            let previousDevices = self.currentSnapshot.devices
            let result = HIDPPBatteryReader.pollAllDevices(previousDevices: previousDevices)
            self.watcher?.updateFeatureDescriptors(result.featureDescriptors)

            let newSnapshot = BatterySnapshot(
                devices: result.devices,
                receiverConnected: result.receiverConnected,
                lastPollAt: Date()
            )

            let forceReload = (reason == "launch" || reason == "manual" || reason == "widgetTap")
            let label: String
            switch reason {
            case "linkWake": label = "唤醒推送"
            case "usbChange": label = "插拔事件"
            case "heartbeat": label = "心跳兜底"
            case "manual", "widgetTap": label = "手动刷新"
            default: label = "事件驱动"
            }

            DispatchQueue.main.async {
                self.commitSnapshot(newSnapshot, syncLabel: label, forceWidgetReload: forceReload)
            }
        }
    }

    private func commitSnapshot(_ newSnapshot: BatterySnapshot, syncLabel: String, forceWidgetReload: Bool) {
        let previousDevices = currentSnapshot.devices
        let meaningfulChange: Bool = {
            guard newSnapshot.devices.count == previousDevices.count else { return true }
            for (a, b) in zip(newSnapshot.devices, previousDevices) {
                if a.name != b.name || a.percentage != b.percentage ||
                    a.chargingState != b.chargingState || a.isWired != b.isWired ||
                    a.isSleeping != b.isSleeping {
                    return true
                }
            }
            return false
        }()

        currentSnapshot = newSnapshot
        lastSyncLabel = syncLabel

        SharedBatteryStore.save(newSnapshot)
        if meaningfulChange || forceWidgetReload {
            WidgetCenter.shared.reloadAllTimelines()
        }

        updateStatusItemAppearance()
        rescheduleAdaptiveHeartbeat(for: newSnapshot)
        rebuildMenu()
        evaluateLowBatteryNotification(for: newSnapshot)
    }

    /// Adaptive fallback heartbeat:
    /// - Receiver unplugged or all mice sleeping -> Timer OFF (0 polling packets; wakes purely on hardware events)
    /// - Charging -> 60s fallback
    /// - Active wireless discharging -> 15 min fallback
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
            self?.triggerPoll(reason: "heartbeat", force: false)
        }
        timer.tolerance = interval >= 600 ? 60 : 5
        heartbeatTimer = timer
    }

    // MARK: - Dynamic Menu Bar Icon & Title

    private func updateStatusItemAppearance() {
        guard let button = statusItem?.button else { return }

        let device = currentSnapshot.primaryDevice
        let symbolName: String
        let tintColor: NSColor?
        let percentText: String

        if let dev = device {
            if dev.chargingState.isCharging {
                symbolName = "bolt.fill"
                tintColor = NSColor.systemGreen
            } else if dev.isSleeping {
                symbolName = "computermouse"
                tintColor = nil
            } else if lowBatteryThreshold > 0 && dev.percentage <= lowBatteryThreshold {
                symbolName = "computermouse.fill"
                tintColor = dev.percentage <= 10 ? NSColor.systemRed : NSColor.systemOrange
            } else {
                symbolName = "computermouse.fill"
                tintColor = nil
            }
            percentText = " \(dev.percentage)%"
        } else {
            symbolName = "computermouse"
            tintColor = nil
            percentText = " --"
        }

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        if let baseImg = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Mouse Battery")?
            .withSymbolConfiguration(symbolConfig) {
            if let tint = tintColor {
                let coloredConfig = symbolConfig.applying(.init(paletteColors: [tint]))
                let coloredImg = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Mouse Battery")?
                    .withSymbolConfiguration(coloredConfig) ?? baseImg
                coloredImg.isTemplate = false
                button.image = coloredImg
            } else {
                baseImg.isTemplate = true
                button.image = baseImg
            }
        }

        button.imagePosition = showMenuBarPercentage ? .imageLeading : .imageOnly
        if showMenuBarPercentage {
            let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            var attrs: [NSAttributedString.Key: Any] = [.font: font]
            if let dev = device, dev.isSleeping {
                attrs[.foregroundColor] = NSColor.secondaryLabelColor
            } else if let dev = device, !dev.chargingState.isCharging, lowBatteryThreshold > 0, dev.percentage <= lowBatteryThreshold {
                attrs[.foregroundColor] = dev.percentage <= 10 ? NSColor.systemRed : NSColor.systemOrange
            }
            button.attributedTitle = NSAttributedString(string: percentText, attributes: attrs)
        } else {
            button.title = ""
        }

        if let dev = device {
            button.toolTip = "\(dev.name) · \(dev.percentage)% (\(dev.statusDescription))"
        } else {
            button.toolTip = "LogiBattery · 未检测到罗技鼠标"
        }
    }

    // MARK: - Menu Construction

    private func rebuildMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if let dev = currentSnapshot.primaryDevice {
            let titleItem = NSMenuItem(title: dev.name, action: nil, keyEquivalent: "")
            titleItem.isEnabled = false
            menu.addItem(titleItem)

            let bolt = dev.chargingState.isCharging ? " ⚡" : ""
            let detailItem = NSMenuItem(
                title: "电量：\(dev.percentage)%\(bolt) · \(dev.statusDescription)",
                action: nil,
                keyEquivalent: ""
            )
            detailItem.isEnabled = false
            menu.addItem(detailItem)

            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            let timeItem = NSMenuItem(
                title: "上次同步：\(formatter.string(from: dev.updatedAt))（\(lastSyncLabel)）",
                action: nil,
                keyEquivalent: ""
            )
            timeItem.isEnabled = false
            menu.addItem(timeItem)
        } else {
            let emptyItem = NSMenuItem(title: "未检测到罗技 HID++ 设备", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        }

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
            item.state = (lowBatteryThreshold == threshold) ? .on : .off
            alertMenu.addItem(item)
        }
        alertMenu.addItem(.separator())
        let testNotify = NSMenuItem(title: "发送测试提醒", action: #selector(sendTestNotification), keyEquivalent: "")
        testNotify.target = self
        alertMenu.addItem(testNotify)
        alertRoot.submenu = alertMenu
        menu.addItem(alertRoot)

        // Menu bar display style submenu
        let displayRoot = NSMenuItem(title: "菜单栏显示", action: nil, keyEquivalent: "")
        let displayMenu = NSMenu()
        let showBoth = NSMenuItem(title: "图标 + 电量百分比", action: #selector(setShowPercentOn), keyEquivalent: "")
        showBoth.target = self
        showBoth.state = showMenuBarPercentage ? .on : .off
        displayMenu.addItem(showBoth)
        let showIconOnly = NSMenuItem(title: "仅显示图标", action: #selector(setShowPercentOff), keyEquivalent: "")
        showIconOnly.target = self
        showIconOnly.state = showMenuBarPercentage ? .off : .on
        displayMenu.addItem(showIconOnly)
        displayRoot.submenu = displayMenu
        menu.addItem(displayRoot)

        // Launch at login toggle
        let loginItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = isLaunchAtLoginEnabled() ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 LogiBattery", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func menuRefreshClicked() {
        triggerPoll(reason: "manual", force: true)
    }

    @objc private func selectThreshold(_ sender: NSMenuItem) {
        lowBatteryThreshold = sender.tag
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

    // MARK: - Low-Battery Notifications

    private func evaluateLowBatteryNotification(for snapshot: BatterySnapshot) {
        let threshold = lowBatteryThreshold
        guard threshold > 0, let dev = snapshot.primaryDevice else { return }

        if dev.chargingState.isPluggedIn || dev.percentage > threshold + 5 {
            notifiedLowBatteryCycle = false
            return
        }

        guard !dev.isSleeping, dev.percentage <= threshold, !notifiedLowBatteryCycle else {
            return
        }

        notifiedLowBatteryCycle = true
        postNotification(
            title: "\(dev.shortName) 电量低",
            body: "当前剩余电量 \(dev.percentage)%，请记得及时充电。",
            percentage: dev.percentage,
            isLow: true
        )
    }

    @objc private func sendTestNotification() {
        let dev = currentSnapshot.primaryDevice
        let name = dev?.shortName ?? "PRO X SUPERLIGHT 2 SE"
        let pct = dev?.percentage ?? 92
        let thresholdText = lowBatteryThreshold > 0 ? "≤ \(lowBatteryThreshold)%" : "当前已关闭"
        postNotification(
            title: "\(name) 电量提醒测试",
            body: "当前鼠标电量 \(pct)%，低电量提醒（\(thresholdText)）已正常工作。",
            percentage: pct,
            isLow: lowBatteryThreshold > 0 && pct <= lowBatteryThreshold
        )
    }

    private func postNotification(title: String, body: String, percentage: Int, isLow: Bool) {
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
                        BatteryBannerController.shared.show(title: title, body: body, percentage: percentage, isLow: isLow)
                    }
                }
            } else {
                // Local ad-hoc signed builds cannot register with usernotificationsd (UNErrorDomain Code=1);
                // seamlessly fall back to our native non-activating frosted-glass top-right HUD banner.
                BatteryBannerController.shared.show(title: title, body: body, percentage: percentage, isLow: isLow)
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

    // MARK: - Launch at Login (User LaunchAgent — reliable without paid notarization)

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
        rebuildMenu()
    }
}
