import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Interactive Refresh Intent (tap widget to refresh immediately)

struct RefreshBatteryIntent: AppIntent {
    static var title: LocalizedStringResource = "刷新罗技设备电量"
    static var description = IntentDescription("立即读取罗技无线鼠标/键盘最新电池电量。")

    func perform() async throws -> some IntentResult {
        SharedBatteryStore.postDarwinRefreshRequest()
        // Wait briefly for the ~8ms cached HID++ read and atomic state.json write
        try? await Task.sleep(nanoseconds: 200_000_000)
        return .result()
    }
}

// MARK: - Timeline Entry & Provider

struct MouseBatteryEntry: TimelineEntry {
    let date: Date
    let snapshot: BatterySnapshot
}

struct MouseBatteryProvider: TimelineProvider {
    func placeholder(in context: Context) -> MouseBatteryEntry {
        MouseBatteryEntry(date: Date(), snapshot: Self.previewSnapshot)
    }

    func getSnapshot(in context: Context, completion: @escaping (MouseBatteryEntry) -> Void) {
        if context.isPreview {
            completion(MouseBatteryEntry(date: Date(), snapshot: Self.previewSnapshot))
            return
        }
        let snapshot = SharedBatteryStore.load() ?? Self.emptySnapshot
        completion(MouseBatteryEntry(date: Date(), snapshot: snapshot))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MouseBatteryEntry>) -> Void) {
        let snapshot = SharedBatteryStore.load() ?? Self.emptySnapshot
        let now = Date()
        let entry = MouseBatteryEntry(date: now, snapshot: snapshot)
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: now) ?? now.addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }

    private static let previewSnapshot = BatterySnapshot(
        devices: [
            MouseBatteryDevice(
                id: "preview-superlight",
                name: "PRO X SUPERLIGHT 2 SE",
                deviceKind: .mouse,
                percentage: 92,
                chargingState: .discharging,
                isWired: false,
                isSleeping: false,
                productId: 0xC547,
                slot: 1,
                updatedAt: Date()
            )
        ],
        receiverConnected: true,
        lastPollAt: Date()
    )

    private static let emptySnapshot = BatterySnapshot(
        devices: [],
        receiverConnected: false,
        lastPollAt: .distantPast
    )
}

// MARK: - Apple-Style Circular Battery Ring

struct AppleBatteryRingView: View {
    let percentage: Int
    let symbolName: String
    let isCharging: Bool
    let isSleeping: Bool
    let diameter: CGFloat
    let lineWidth: CGFloat

    private var ringColor: Color {
        if isCharging {
            return Color(red: 0.20, green: 0.84, blue: 0.35)
        }
        if percentage <= 10 {
            return .red
        }
        if percentage <= 20 {
            return .orange
        }
        return Color(red: 0.20, green: 0.84, blue: 0.35)
    }

    private var progress: CGFloat {
        CGFloat(max(0, min(100, percentage))) / 100.0
    }

    var body: some View {
        ZStack {
            // Track ring
            Circle()
                .stroke(
                    Color.primary.opacity(0.16),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )

            // Progress arc (symmetric 12 o'clock cutout when charging)
            Circle()
                .trim(
                    from: isCharging ? 0.045 : 0.0,
                    to: isCharging ? max(0.046, min(progress, 0.955)) : max(0.001, progress)
                )
                .stroke(
                    ringColor.opacity(isSleeping ? 0.60 : 1.0),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))

            // Centered device icon (mouse / keyboard / headset / gamepad)
            Image(systemName: symbolName)
                .font(.system(size: diameter * 0.37, weight: .medium))
                .foregroundStyle(isSleeping ? Color.primary.opacity(0.65) : Color.primary)

            // 12 o'clock charging bolt
            if isCharging {
                Image(systemName: "bolt.fill")
                    .font(.system(size: lineWidth * 1.45, weight: .bold))
                    .foregroundStyle(.primary)
                    .shadow(color: .black.opacity(0.25), radius: 1, x: 0, y: 0.5)
                    .offset(y: -diameter / 2)
            }
        }
        .frame(width: diameter, height: diameter)
    }
}

// MARK: - Widget Views (Single & Multi-Device Adaptive)

struct LogiBatteryWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: MouseBatteryEntry

    var body: some View {
        Button(intent: RefreshBatteryIntent()) {
            switch family {
            case .systemMedium:
                mediumView
            default:
                smallView
            }
        }
        .buttonStyle(.plain)
        .containerBackground(.fill.tertiary, for: .widget)
    }

    // MARK: Small (1x1)

    @ViewBuilder
    private var smallView: some View {
        let devices = entry.snapshot.devices
        if devices.isEmpty {
            disconnectedSmallView
        } else if devices.count == 1, let device = devices.first {
            VStack(spacing: 8) {
                AppleBatteryRingView(
                    percentage: device.percentage,
                    symbolName: device.hasChargingError ? "exclamationmark.triangle.fill" : device.deviceKind.sfSymbolName(sleeping: device.isUnavailable),
                    isCharging: device.isActivelyCharging,
                    isSleeping: device.isUnavailable,
                    diameter: 74,
                    lineWidth: 8.5
                )
                .padding(.top, 2)

                VStack(spacing: 2) {
                    Text("\(device.percentageText)")
                        .font(.system(size: 21, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(device.isUnavailable ? .secondary : .primary)

                    Text(device.isUnavailable || device.hasChargingError ? device.statusDescription : device.shortName)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // 2-4 devices: Apple Batteries-style 2x2 grid
            let shown = Array(devices.prefix(4))
            let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(shown) { device in
                    VStack(spacing: 3) {
                        AppleBatteryRingView(
                            percentage: device.percentage,
                            symbolName: device.hasChargingError ? "exclamationmark.triangle.fill" : device.deviceKind.sfSymbolName(sleeping: device.isUnavailable),
                            isCharging: device.isActivelyCharging,
                            isSleeping: device.isUnavailable,
                            diameter: 42,
                            lineWidth: 5
                        )
                        Text("\(device.percentageText)")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(device.isUnavailable ? .secondary : .primary)
                    }
                }
            }
            .padding(2)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Medium (2x1)

    @ViewBuilder
    private var mediumView: some View {
        let devices = entry.snapshot.devices
        if devices.isEmpty {
            HStack(spacing: 14) {
                AppleBatteryRingView(
                    percentage: 0,
                    symbolName: "computermouse",
                    isCharging: false,
                    isSleeping: true,
                    diameter: 76,
                    lineWidth: 8.5
                )
                VStack(alignment: .leading, spacing: 4) {
                    Text("未检测到罗技设备")
                        .font(.system(size: 14, weight: .semibold))
                    Text("点击此小组件重新检测")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if devices.count == 1, let device = devices.first {
            // Single device: rich detail card
            HStack(spacing: 18) {
                AppleBatteryRingView(
                    percentage: device.percentage,
                    symbolName: device.hasChargingError ? "exclamationmark.triangle.fill" : device.deviceKind.sfSymbolName(sleeping: device.isUnavailable),
                    isCharging: device.isActivelyCharging,
                    isSleeping: device.isUnavailable,
                    diameter: 84,
                    lineWidth: 9.5
                )

                VStack(alignment: .leading, spacing: 5) {
                    Text(device.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(device.percentageText)")
                            .font(.system(size: 32, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(device.isUnavailable ? .secondary : .primary)

                        if device.isActivelyCharging {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(Color(red: 0.20, green: 0.84, blue: 0.35))
                        }
                    }

                    if let remaining = device.runtimeText {
                        Text(remaining).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        Text(device.statusDescription)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)

                        Text("·")
                            .foregroundStyle(.tertiary)

                        Text(device.updatedAt, style: .time)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // Multi-device (2-4 devices): Apple Batteries-style horizontal row of rings
            let shown = Array(devices.prefix(4))
            HStack(spacing: 0) {
                ForEach(shown) { device in
                    VStack(spacing: 7) {
                        AppleBatteryRingView(
                            percentage: device.percentage,
                            symbolName: device.hasChargingError ? "exclamationmark.triangle.fill" : device.deviceKind.sfSymbolName(sleeping: device.isUnavailable),
                            isCharging: device.isActivelyCharging,
                            isSleeping: device.isUnavailable,
                            diameter: 60,
                            lineWidth: 6.8
                        )

                        VStack(spacing: 1) {
                            Text("\(device.percentageText)")
                                .font(.system(size: 15, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(device.isUnavailable ? .secondary : .primary)

                            Text(device.isUnavailable || device.hasChargingError ? device.statusDescription : device.shortName)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var disconnectedSmallView: some View {
        VStack(spacing: 8) {
            AppleBatteryRingView(
                percentage: 0,
                symbolName: "computermouse",
                isCharging: false,
                isSleeping: true,
                diameter: 74,
                lineWidth: 8.5
            )
            VStack(spacing: 2) {
                Text("--%")
                    .font(.system(size: 21, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                Text("未连接")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Widget Entry Point

@main
struct LogiBatteryWidget: Widget {
    let kind: String = "LogiBatteryWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: MouseBatteryProvider()) { entry in
            LogiBatteryWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("罗技设备电量")
        .description("实时查看罗技无线鼠标、键盘等外设电量与充电状态，支持多设备同屏显示，点击可立即刷新。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
