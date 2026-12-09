import AppKit
import Foundation

/// Lightweight, non-activating native macOS frosted-glass floating banner
/// positioned in the top-right Notification Center slot. Used automatically when
/// `UNUserNotificationCenter` is unavailable/unauthorized (e.g., local ad-hoc signed builds).
final class BatteryBannerController {
    static let shared = BatteryBannerController()

    private var panel: NSPanel?
    private var dismissWorkItem: DispatchWorkItem?

    private init() {}

    func show(title: String, body: String, percentage: Int, isLow: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.presentBanner(title: title, body: body, percentage: percentage, isLow: isLow)
        }
    }

    private func presentBanner(title: String, body: String, percentage: Int, isLow: Bool) {
        dismissWorkItem?.cancel()
        panel?.orderOut(nil)
        panel = nil

        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }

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
            title: title,
            body: body,
            percentage: percentage,
            isLow: isLow,
            onDismiss: { [weak self] in
                self?.dismiss()
            }
        )
        p.contentView = contentView
        p.orderFrontRegardless()
        self.panel = p

        // Gentle macOS notification chime
        NSSound(named: NSSound.Name("Glass"))?.play()

        // Smooth slide-in + fade-in
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().setFrame(finalFrame, display: true)
            p.animator().alphaValue = 1.0
        }

        let work = DispatchWorkItem { [weak self] in
            self?.dismiss()
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: work)
    }

    func dismiss() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        guard let p = panel else { return }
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
        })
    }
}

private final class BannerContentView: NSView {
    private let onDismiss: () -> Void

    init(frame: NSRect, title: String, body: String, percentage: Int, isLow: Bool, onDismiss: @escaping () -> Void) {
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

        // Left circular battery ring icon
        let ringView = MiniBatteryRingView(
            frame: NSRect(x: 15, y: (frame.height - 44) / 2, width: 44, height: 44),
            percentage: percentage,
            isLow: isLow
        )
        effect.addSubview(ringView)

        // Title label
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.frame = NSRect(x: 70, y: frame.height - 32, width: frame.width - 84, height: 18)
        effect.addSubview(titleLabel)

        // Body label
        let bodyLabel = NSTextField(labelWithString: body)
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

    init(frame: NSRect, percentage: Int, isLow: Bool) {
        self.percentage = max(0, min(100, percentage))
        self.isLow = isLow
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

        // Background track
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.round)
        ctx.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.16).cgColor)
        ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        ctx.strokePath()

        // Progress arc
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

        // Mouse SF Symbol centered inside ring
        let cfg = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
            .applying(.init(paletteColors: [.labelColor]))
        if let img = NSImage(systemSymbolName: "computermouse.fill", accessibilityDescription: nil)?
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
