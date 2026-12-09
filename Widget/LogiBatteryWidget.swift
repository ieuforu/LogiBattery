import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Interactive Refresh Intent (tap widget to refresh immediately)

struct RefreshBatteryIntent: AppIntent {
    static var title: LocalizedStringResource = "刷新鼠标电量"
    static var description = IntentDescription("立即读取罗技鼠标最新电池电量。")

    func perform() async throws -> some IntentResult {
        SharedBatteryStore.postDarwinRefreshRequest()
        // Give the background helper ~300ms to finish the ~58ms HID++ query and write state.json
        try? await Task.sleep(nanoseconds: 300_000_000)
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
        // Also nudge running menu bar app in case it hasn't polled recently
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: now) ?? now.addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }

    private static let previewSnapshot = BatterySnapshot(
        devices: [
            MouseBatteryDevice(
                id: "preview-superlight",
                name: "PRO X SUPERLIGHT 2 SE",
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

            // Progress arc (when charging, leave a clean symmetric cutout at 12 o'clock for the bolt)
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

            // Centered mouse icon
            Image(systemName: isSleeping ? "computermouse" : "computermouse.fill")
                .font(.system(size: diameter * 0.38, weight: .medium))
                .foregroundStyle(isSleeping ? Color.primary.opacity(0.65) : Color.primary)

            // 12 o'clock charging bolt (matches Apple Batteries widget AirPods charging ring)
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

// MARK: - Widget Views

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

    private var smallView: some View {
        Group {
            if let device = entry.snapshot.primaryDevice {
                VStack(spacing: 8) {
                    AppleBatteryRingView(
                        percentage: device.percentage,
                        isCharging: device.chargingState.isCharging,
                        isSleeping: device.isSleeping,
                        diameter: 74,
                        lineWidth: 8.5
                    )
                    .padding(.top, 2)

                    VStack(spacing: 2) {
                        Text("\(device.percentage)%")
                            .font(.system(size: 21, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(device.isSleeping ? .secondary : .primary)

                        Text(device.isSleeping ? "休眠中" : device.shortName)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                disconnectedSmallView
            }
        }
    }

    private var mediumView: some View {
        Group {
            if let device = entry.snapshot.primaryDevice {
                HStack(spacing: 18) {
                    AppleBatteryRingView(
                        percentage: device.percentage,
                        isCharging: device.chargingState.isCharging,
                        isSleeping: device.isSleeping,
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
                            Text("\(device.percentage)%")
                                .font(.system(size: 32, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(device.isSleeping ? .secondary : .primary)

                            if device.chargingState.isCharging {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(Color(red: 0.20, green: 0.84, blue: 0.35))
                            }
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
                HStack(spacing: 14) {
                    AppleBatteryRingView(
                        percentage: 0,
                        isCharging: false,
                        isSleeping: true,
                        diameter: 76,
                        lineWidth: 8.5
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        Text("未检测到罗技鼠标")
                            .font(.system(size: 14, weight: .semibold))
                        Text("点击此小组件重新检测")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var disconnectedSmallView: some View {
        VStack(spacing: 8) {
            AppleBatteryRingView(
                percentage: 0,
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
        .configurationDisplayName("鼠标电量")
        .description("实时查看罗技 Lightspeed 无线鼠标电量与充电状态，点击可立即刷新。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
