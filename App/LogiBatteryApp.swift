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
    private var statusItem: NSStatusItem!
    private var watcher: LogitechHardwareWatcher?
    private var pollTimer: Timer?
    private let pollQueue = DispatchQueue(label: "local.logibattery.poll", qos: .utility)

    private var currentSnapshot: BatterySnapshot = SharedBatteryStore.load()
        ?? BatterySnapshot(devices: [], receiverConnected: false, lastPollAt: .distantPast)
    private var isPolling = false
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
        // Ensure only one instance runs
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "local.logibattery.app")
        if running.count > 1 {
            NSApp.terminate(nil)
            return
        }

        setupNotifications()
        setupStatusItem()
        setupObservers()

        // Start event-driven IOKit USB & HID++ broadcast watcher (0% idle CPU)
        let hwWatcher = LogitechHardwareWatcher { [weak self] in
            self?.triggerPoll(reason: "hardwareEvent")
        }
        hwWatcher.start()
        self.watcher = hwWatcher

        // Gentle fallback timer every 5 minutes (300s)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            self?.triggerPoll(reason: "timer")
        }
        pollTimer?.tolerance = 30

        // Immediate initial poll
        triggerPoll(reason: "launch")
    }

    func applicationWillTerminate(_ notification: Notification) {
        watcher?.stop()
        pollTimer?.invalidate()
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
        // Refresh when Mac wakes from sleep
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        // Listen for interactive refresh requests from the sandboxed WidgetKit extension via Darwin notifications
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
            self?.triggerPoll(reason: "wake")
        }
    }

    @objc private func handleWidgetRefreshRequest() {
        triggerPoll(reason: "widgetTap")
    }

    // MARK: - Polling & State Sync

    private func triggerPoll(reason: String) {
        pollQueue.async { [weak self] in
            guard let self = self, !self.isPolling else { return }
            self.isPolling = true
            self.watcher?.suppressNotifications(for: 2.0)
            defer {
                self.watcher?.suppressNotifications(for: 1.5)
                self.isPolling = false
            }

            let previousDevices = self.currentSnapshot.devices
            let result = HIDPPBatteryReader.pollAllDevices(previousDevices: previousDevices)
            let newSnapshot = BatterySnapshot(
                devices: result.devices,
                receiverConnected: result.receiverConnected,
                lastPollAt: Date()
            )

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

            SharedBatteryStore.save(newSnapshot)
            if meaningfulChange || reason == "launch" || reason == "manual" || reason == "widgetTap" {
                WidgetCenter.shared.reloadAllTimelines()
            }

            DispatchQueue.main.async {
                self.currentSnapshot = newSnapshot
                self.updateStatusItemAppearance()
                self.rebuildMenu()
                self.evaluateLowBatteryNotification(for: newSnapshot)
            }
        }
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
                title: "上次读取：\(formatter.string(from: dev.updatedAt))",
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
        triggerPoll(reason: "manual")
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
            body: "当前剩余电量 \(dev.percentage)%，请记得及时充电。"
        )
    }

    @objc private func sendTestNotification() {
        let dev = currentSnapshot.primaryDevice
        let name = dev?.shortName ?? "PRO X SUPERLIGHT 2 SE"
        let pct = dev?.percentage ?? 92
        postNotification(
            title: "\(name) 电量提醒测试",
            body: "当前鼠标电量 \(pct)%，低电量提醒（≤ \(lowBatteryThreshold)%）已正常工作。"
        )
    }

    private func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { _ in }
    }

    // Show notification banner even while active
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
