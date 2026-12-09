import Foundation

public enum ChargingState: String, Codable, Sendable {
    case discharging
    case recharging
    case almostFull
    case full
    case slowRecharge
    case error
    case unknown

    public var isCharging: Bool {
        switch self {
        case .recharging, .almostFull, .slowRecharge:
            return true
        case .full, .discharging, .error, .unknown:
            return false
        }
    }

    public var isPluggedIn: Bool {
        switch self {
        case .recharging, .almostFull, .full, .slowRecharge:
            return true
        case .discharging, .error, .unknown:
            return false
        }
    }

    public var localizedLabel: String {
        switch self {
        case .recharging, .slowRecharge:
            return "充电中"
        case .almostFull:
            return "即将充满"
        case .full:
            return "已充满"
        case .discharging:
            return "使用中"
        case .error:
            return "异常"
        case .unknown:
            return "未知"
        }
    }
}

public struct MouseBatteryDevice: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var percentage: Int
    public var chargingState: ChargingState
    public var isWired: Bool
    public var isSleeping: Bool
    public var productId: Int
    public var slot: UInt8
    public var updatedAt: Date

    public init(
        id: String,
        name: String,
        percentage: Int,
        chargingState: ChargingState,
        isWired: Bool,
        isSleeping: Bool,
        productId: Int,
        slot: UInt8,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.percentage = max(0, min(100, percentage))
        self.chargingState = chargingState
        self.isWired = isWired
        self.isSleeping = isSleeping
        self.productId = productId
        self.slot = slot
        self.updatedAt = updatedAt
    }

    /// Compact display name suitable for 1x1 widget (e.g. "PRO X SUPERLIGHT 2 SE" -> "SUPERLIGHT 2 SE")
    public var shortName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.uppercased().hasPrefix("PRO X ") {
            return String(trimmed.dropFirst(6))
        }
        if trimmed.uppercased().hasPrefix("LOGITECH ") {
            return String(trimmed.dropFirst(9))
        }
        return trimmed.isEmpty ? "Logitech 鼠标" : trimmed
    }

    public var statusDescription: String {
        if chargingState.isCharging {
            return chargingState.localizedLabel
        }
        if isWired && chargingState == .full {
            return "有线 · 已充满"
        }
        if isSleeping {
            return "休眠中"
        }
        return isWired ? "有线连接" : "无线连接"
    }
}

public struct BatterySnapshot: Codable, Equatable, Sendable {
    public var devices: [MouseBatteryDevice]
    public var receiverConnected: Bool
    public var lastPollAt: Date

    public init(devices: [MouseBatteryDevice], receiverConnected: Bool, lastPollAt: Date = Date()) {
        self.devices = devices
        self.receiverConnected = receiverConnected
        self.lastPollAt = lastPollAt
    }

    public var primaryDevice: MouseBatteryDevice? {
        devices.first
    }
}

public enum SharedBatteryStore {
    public static let sharedDirectoryPath = "/Users/Shared/LogiBattery"
    public static let stateFilePath = "/Users/Shared/LogiBattery/state.json"
    public static let darwinRefreshNotification = "local.logibattery.requestRefresh" as CFString

    public static func postDarwinRefreshRequest() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(darwinRefreshNotification),
            nil,
            nil,
            true
        )
    }

    public static var stateFileURL: URL {
        URL(fileURLWithPath: stateFilePath)
    }

    public static func save(_ snapshot: BatterySnapshot) {
        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: sharedDirectoryPath, isDirectory: true)
        if !fm.fileExists(atPath: sharedDirectoryPath) {
            try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [
                .posixPermissions: 0o755
            ])
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: stateFileURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stateFilePath)
    }

    public static func load() -> BatterySnapshot? {
        guard let data = try? Data(contentsOf: stateFileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(BatterySnapshot.self, from: data)
    }
}
