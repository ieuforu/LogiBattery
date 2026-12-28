import Foundation

public enum DeviceKind: String, Codable, Sendable {
    case mouse
    case keyboard
    case trackpad
    case headset
    case gamepad
    case other

    public func sfSymbolName(sleeping: Bool) -> String {
        switch self {
        case .mouse:
            return sleeping ? "computermouse" : "computermouse.fill"
        case .keyboard:
            return sleeping ? "keyboard" : "keyboard.fill"
        case .trackpad:
            return sleeping ? "rectangle" : "rectangle.fill"
        case .headset:
            return "headphones"
        case .gamepad:
            return sleeping ? "gamecontroller" : "gamecontroller.fill"
        case .other:
            return sleeping ? "computermouse" : "computermouse.fill"
        }
    }

    public static func fromHIDPPDeviceType(_ code: UInt8) -> DeviceKind {
        switch code {
        case 0, 2: return .keyboard
        case 3, 5: return .mouse
        case 4: return .trackpad
        case 8: return .headset
        case 12: return .gamepad
        default: return .other
        }
    }
}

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
        case .recharging: return "充电中"
        case .slowRecharge: return "慢速充电"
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

/// Preserve the wire values. Missing bytes and unsupported fields are not zero.
public struct BatteryDetails: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable { case percentage, level, voltage }
    var source: Source
    var featureVersion: UInt8?
    var statusCode: UInt8?
    var externalPower: UInt8?
    var fastCharging: UInt8?
    // Keep the status bit for diagnostics. It does not prove a battery is absent.
    var removableBattery: UInt8?
    var millivolts: Int?
}

public struct MouseBatteryDevice: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var deviceKind: DeviceKind
    public var percentage: Int
    public var chargingState: ChargingState
    public var isWired: Bool
    public var isSleeping: Bool
    public var productId: Int
    public var slot: UInt8
    public var updatedAt: Date
    public var details: BatteryDetails?
    public var isStale = false
    public var estimatedHours: Int?
    // Set only for ambiguous names, so two identical wireless devices stay separate.
    var identitySuffix: String?

    var powerKey: String {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (key.isEmpty || name == "Logitech 设备" ? id : key) + (identitySuffix ?? "")
    }

    var isUnavailable: Bool { isSleeping || isStale }
    var isActivelyCharging: Bool { !isUnavailable && chargingState.isCharging }
    var isOnBattery: Bool {
        !isUnavailable && !isWired && chargingState == .discharging && (details?.externalPower ?? 0) == 0
    }
    var hasChargingError: Bool { !isUnavailable && chargingState == .error }
    var percentageText: String {
        let approximate = details.map { $0.source != .percentage } ?? false
        return (approximate ? "≈" : "") + "\(percentage)%"
    }
    var runtimeText: String? {
        guard isOnBattery, let hours = estimatedHours else { return nil }
        return hours > 0 ? "预计剩余约 \(hours) 小时" : "预计剩余不足 1 小时"
    }

    public init(
        id: String,
        name: String,
        deviceKind: DeviceKind = .mouse,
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
        self.deviceKind = deviceKind
        self.percentage = max(0, min(100, percentage))
        self.chargingState = chargingState
        self.isWired = isWired
        self.isSleeping = isSleeping
        self.productId = productId
        self.slot = slot
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, deviceKind, percentage, chargingState, isWired, isSleeping, productId, slot, updatedAt
        case details, isStale, estimatedHours, identitySuffix
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        deviceKind = try c.decodeIfPresent(DeviceKind.self, forKey: .deviceKind) ?? .mouse
        percentage = max(0, min(100, try c.decode(Int.self, forKey: .percentage)))
        chargingState = try c.decode(ChargingState.self, forKey: .chargingState)
        isWired = try c.decode(Bool.self, forKey: .isWired)
        isSleeping = try c.decode(Bool.self, forKey: .isSleeping)
        productId = try c.decode(Int.self, forKey: .productId)
        slot = try c.decode(UInt8.self, forKey: .slot)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        details = try c.decodeIfPresent(BatteryDetails.self, forKey: .details)
        isStale = try c.decodeIfPresent(Bool.self, forKey: .isStale) ?? false
        estimatedHours = try c.decodeIfPresent(Int.self, forKey: .estimatedHours)
        identitySuffix = try c.decodeIfPresent(String.self, forKey: .identitySuffix)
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
        return trimmed.isEmpty ? "Logitech 设备" : trimmed
    }

    public var statusDescription: String {
        if isSleeping { return "休眠中" }
        let link = isWired ? "有线" : "无线"
        if isStale { return link + " · 等待响应" }
        switch chargingState {
        case .error: return "充电异常"
        case .unknown: return link + " · 状态未知"
        case .full: return link + " · 已充满"
        case .discharging:
            if isWired || details?.externalPower == 1 { return link + " · 未充电" }
            return "无线连接"
        default:
            let label = details?.fastCharging == 1 ? "快速充电" : chargingState.localizedLabel
            return link + " · " + label
        }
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

    /// For menu bar summary: prefer any actively charging device or the lowest-battery awake device.
    public var primaryDevice: MouseBatteryDevice? {
        if devices.count <= 1 { return devices.first }
        if let error = devices.first(where: { $0.hasChargingError }) { return error }
        if let charging = devices.first(where: { $0.isActivelyCharging }) {
            return charging
        }
        let awake = devices.filter { !$0.isUnavailable }
        if let lowestAwake = awake.min(by: { $0.percentage < $1.percentage }) {
            return lowestAwake
        }
        return devices.min(by: { $0.percentage < $1.percentage })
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
