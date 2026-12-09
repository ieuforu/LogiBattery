import AppKit
import Foundation

struct BannerPayload: Codable {
    let title: String
    let body: String
    let percentage: Int
    let isLow: Bool
    let symbolName: String
}

/// Launches an isolated, ephemeral child instance of `LogiBattery --banner <base64>`
/// to present the native frosted-glass top-right banner and sound chime.
/// Once the 5s banner fades out, the child process exits and macOS reclaims 100% of
/// Metal GPU and CoreAudio memory—keeping the resident menu bar process locked at ~12–13 MB.
final class BatteryBannerController {
    static let shared = BatteryBannerController()

    private var panel: NSPanel?
    private var dismissWorkItem: DispatchWorkItem?
    private var activeChildProcess: Process?

    private init() {}

    func showInIsolatedProcess(title: String, body: String, percentage: Int, isLow: Bool, symbolName: String) {
        let payload = BannerPayload(
            title: title,
            body: body,
            percentage: percentage,
            isLow: isLow,
            symbolName: symbolName
        )
        guard let json = try? JSONEncoder().encode(payload),
              let execPath = Bundle.main.executablePath else {
            return
        }
        let encoded = json.base64EncodedString()

        DispatchQueue.main.async { [weak self] in
            // Terminate any previous banner still fading
            if let existing = self?.activeChildProcess, existing.isRunning {
                existing.terminate()
            }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: execPath)
            proc.arguments = ["--banner", encoded]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            proc.terminationHandler = { [weak self] finished in
                DispatchQueue.main.async {
                    if self?.activeChildProcess === finished {
                        self?.activeChildProcess = nil
                    }
                }
            }
            do {
                try proc.run()
                self?.activeChildProcess = proc
            } catch {
                // Fallback in-process only if spawning unexpectedly fails
                self?.presentBanner(payload: payload, terminateOnDismiss: false)
            }
        }
    }

    /// Entry point when the executable is launched with `--banner <base64>`.
    static func runStandaloneBannerMode(base64Payload: String) {
        guard let data = Data(base64Encoded: base64Payload),
              let payload = try? JSONDecoder().decode(BannerPayload.self, from: data) else {
            exit(0)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = StandaloneBannerDelegate(payload: payload)
        app.delegate = delegate
        app.run()
    }

    fileprivate func presentBanner(payload: BannerPayload, terminateOnDismiss: Bool) {
        dismissWorkItem?.cancel()
        panel?.orderOut(nil)
        panel = nil

        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            if terminateOnDismiss { NSApp.terminate(nil) }
            return
        }

        let bannerWidth: CGFloat = 336
        let bannerHeight: CGFloat = 74
        let rightMargin: CGFloat = 16
        let topMargin: CGFloat = 14

        let visible = screen.visibleFrame
        let finalFrame = NSRect(
            x: visible.maxX - bannerWidth - rightMargin,
            y: visible.maxY - bannerHeight - topMargin,
            width: bannerWidth,
            height: bannerHeight
        )
        let startFrame = NSRect(
            x: visible.maxX + 12,
            y: finalFrame.origin.y,
            width: bannerWidth,
            height: bannerHeight
        )

        let p = NSPanel(
            contentRect: startFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.ignoresMouseEvents = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.alphaValue = 0

        let contentView = BannerContentView(
            frame: NSRect(x: 0, y: 0, width: bannerWidth, height: bannerHeight),
            payload: payload,
            onDismiss: { [weak self] in
                self?.dismiss(terminateAfter: terminateOnDismiss)
            }
        )
        p.contentView = contentView
        p.orderFrontRegardless()
        self.panel = p

        NSSound(named: NSSound.Name("Glass"))?.play()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().setFrame(finalFrame, display: true)
            p.animator().alphaValue = 1.0
        }

        let work = DispatchWorkItem { [weak self] in
            self?.dismiss(terminateAfter: terminateOnDismiss)
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: work)
    }

    private func dismiss(terminateAfter: Bool) {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        guard let p = panel else {
            if terminateAfter { NSApp.terminate(nil) }
            return
        }
        let targetFrame = NSRect(
            x: p.frame.origin.x + 28,
            y: p.frame.origin.y,
            width: p.frame.width,
            height: p.frame.height
        )
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            p.animator().setFrame(targetFrame, display: true)
            p.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            p.orderOut(nil)
            if self?.panel === p {
                self?.panel = nil
            }
            if terminateAfter {
                NSApp.terminate(nil)
            }
        })
    }
}

private final class StandaloneBannerDelegate: NSObject, NSApplicationDelegate {
    private let payload: BannerPayload

    init(payload: BannerPayload) {
        self.payload = payload
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        BatteryBannerController.shared.presentBanner(payload: payload, terminateOnDismiss: true)
    }
}

private final class BannerContentView: NSView {
    private let onDismiss: () -> Void

    init(frame: NSRect, payload: BannerPayload, onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        super.init(frame: frame)
        wantsLayer = true

        let effect = NSVisualEffectView(frame: bounds)
        effect.autoresizingMask = [.width, .height]
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 16
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.75
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        addSubview(effect)

        let ringView = MiniBatteryRingView(
            frame: NSRect(x: 15, y: (frame.height - 44) / 2, width: 44, height: 44),
            percentage: payload.percentage,
            isLow: payload.isLow,
            symbolName: payload.symbolName
        )
        effect.addSubview(ringView)

        let titleLabel = NSTextField(labelWithString: payload.title)
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.frame = NSRect(x: 70, y: frame.height - 32, width: frame.width - 84, height: 18)
        effect.addSubview(titleLabel)

        let bodyLabel = NSTextField(labelWithString: payload.body)
        bodyLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        bodyLabel.textColor = .secondaryLabelColor
        bodyLabel.lineBreakMode = .byWordWrapping
        bodyLabel.maximumNumberOfLines = 2
        bodyLabel.frame = NSRect(x: 70, y: 11, width: frame.width - 84, height: 30)
        effect.addSubview(bodyLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        onDismiss()
    }
}

private final class MiniBatteryRingView: NSView {
    private let percentage: Int
    private let isLow: Bool
    private let symbolName: String

    init(frame: NSRect, percentage: Int, isLow: Bool, symbolName: String) {
        self.percentage = max(0, min(100, percentage))
        self.isLow = isLow
        self.symbolName = symbolName
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let lineWidth: CGFloat = 4.5
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = (min(bounds.width, bounds.height) - lineWidth) / 2

        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.round)
        ctx.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.16).cgColor)
        ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        ctx.strokePath()

        let ringColor: NSColor
        if isLow || percentage <= 10 {
            ringColor = percentage <= 10 ? .systemRed : .systemOrange
        } else if percentage <= 20 {
            ringColor = .systemOrange
        } else {
            ringColor = NSColor(red: 0.20, green: 0.84, blue: 0.35, alpha: 1.0)
        }
        ctx.setStrokeColor(ringColor.cgColor)
        let startAngle = CGFloat.pi / 2
        let endAngle = startAngle - CGFloat.pi * 2 * (CGFloat(percentage) / 100.0)
        ctx.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
        ctx.strokePath()

        let cfg = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
            .applying(.init(paletteColors: [.labelColor]))
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) {
            let sz = img.size
            let drawRect = NSRect(
                x: center.x - sz.width / 2,
                y: center.y - sz.height / 2,
                width: sz.width,
                height: sz.height
            )
            img.draw(in: drawRect)
        }
    }
}
