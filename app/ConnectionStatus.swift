import AppKit

struct ConnectionStatusPresentation {
    let title: String
    let detail: String
    let color: NSColor
    static func make(health: Health?, operation: String?, now: Date = Date()) -> Self {
        if let operation {
            return Self(title: operation, detail: "请稍候，操作完成后会更新连接状态。", color: .systemOrange)
        }
        if let health, health.disabled {
            return Self(title: health.title, detail: health.explanation, color: .systemRed)
        }
        if let health, health.pids.isEmpty {
            return Self(title: "连接服务未运行", detail: "如无法穿屏，可点击菜单中的“恢复连接”。", color: .systemRed)
        }
        if let health, health.recentActivity, let date = health.activityAt,
           date <= now, now.timeIntervalSince(date) < ConnectionEvidence.freshness {
            let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss"
            return Self(title: "已连接", detail: "最近检测到穿屏 · \(formatter.string(from: date))\n空闲时可能暂时无法确认。", color: .systemGreen)
        }
        if let date = health?.failureAt, date <= now, now.timeIntervalSince(date) < ConnectionEvidence.freshness {
            return Self(title: "暂时无法确认连接", detail: "系统最近报告设备不可用或连接失败。\n如无法穿屏，可再次点击“恢复连接”。", color: .secondaryLabelColor)
        }
        return Self(title: "暂时无法确认连接", detail: "暂时没有可用的穿屏记录，不代表未连接。\n鼠标能穿屏，就说明连接可用。", color: .secondaryLabelColor)
    }
}

private final class ConnectionStatusView: NSView {
    private let dot = NSImageView()
    private let heading = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        detail.font = .systemFont(ofSize: 11); detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 4
        dot.frame = NSRect(x: 16, y: 63, width: 10, height: 10)
        heading.frame = NSRect(x: 34, y: 59, width: 242, height: 20)
        detail.frame = NSRect(x: 34, y: 8, width: 242, height: 50)
        addSubview(dot); addSubview(heading); addSubview(detail)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func update(_ presentation: ConnectionStatusPresentation) {
        heading.stringValue = presentation.title; detail.stringValue = presentation.detail
        dot.image = ConnectionStatusUI.dotImage(presentation.color)
        dot.setAccessibilityLabel(presentation.title)
    }
}

final class ConnectionStatusUI: NSObject, NSMenuDelegate {
    private let button: NSStatusBarButton
    private let menuItem: NSMenuItem
    private let bubble: NSPanel
    private let bubbleView = ConnectionStatusView(frame: NSRect(x: 0, y: 0, width: 296, height: 96))
    private var pendingHover: DispatchWorkItem?
    private var inside = false
    private var menuOpen = false
    private var visibleUntil: Date?
    private var announcement: ConnectionStatusPresentation?
    private var presentation = ConnectionStatusPresentation.make(health: nil, operation: "正在检查…")
    var onHover: (() -> Void)?

    init(button: NSStatusBarButton, menuItem: NSMenuItem) {
        self.button = button; self.menuItem = menuItem
        bubble = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 296, height: 96),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        bubble.title = "通用控制连接状态"
        bubble.level = .popUpMenu; bubble.isOpaque = false; bubble.backgroundColor = .clear
        bubble.hasShadow = true; bubble.ignoresMouseEvents = true; bubble.isReleasedWhenClosed = false
        bubble.collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
        let background = NSVisualEffectView(frame: bubbleView.bounds)
        background.material = .popover; background.state = .active
        background.wantsLayer = true; background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true
        background.addSubview(bubbleView); bubble.contentView = background
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        button.addTrackingArea(area)
        update(presentation)
    }
    func update(_ value: ConnectionStatusPresentation) {
        presentation = value
        if visibleUntil.map({ $0 <= Date() }) == true {
            visibleUntil = nil; announcement = nil
            bubble.orderOut(nil); inside = false
        }
        let shown = announcement ?? value
        menuItem.title = shown.title; menuItem.image = Self.dotImage(shown.color)
        menuItem.toolTip = shown.detail
        button.setAccessibilityLabel("通用控制结界，\(value.title)")
        button.setAccessibilityHelp(value.detail)
        bubbleView.update(shown)
    }
    @objc(mouseEntered:) func mouseEntered(with event: NSEvent) {
        inside = true; pendingHover?.cancel()
        onHover?()
        let item = DispatchWorkItem { [weak self] in self?.showBubble() }
        pendingHover = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }
    @objc(mouseExited:) func mouseExited(with event: NSEvent) {
        inside = false; pendingHover?.cancel()
        if visibleUntil.map({ $0 > Date() }) != true { bubble.orderOut(nil) }
    }
    private func showBubble() {
        guard (inside || visibleUntil.map({ $0 > Date() }) == true), !menuOpen, let host = button.window else { return }
        let anchor = host.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = host.screen?.visibleFrame ?? anchor
        let x = max(screen.minX + 8, min(anchor.midX - 148, screen.maxX - 304))
        let y = max(screen.minY + 8, anchor.minY - 103)
        bubble.setFrameOrigin(NSPoint(x: x, y: y)); bubble.orderFrontRegardless()
    }
    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true; pendingHover?.cancel(); bubble.orderOut(nil); onHover?()
    }
    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        if visibleUntil.map({ $0 > Date() }) == true { showBubble() }
    }
    func hide() {
        inside = false; pendingHover?.cancel(); visibleUntil = nil; announcement = nil; bubble.orderOut(nil)
    }
    func showForMoment() {
        announcement = nil; visibleUntil = Date().addingTimeInterval(4)
        update(presentation); showBubble()
        onHover?()
    }
    func announce(_ title: String, detail: String) {
        // Blue means an operation result; only fresh connection evidence is green.
        announcement = ConnectionStatusPresentation(title: title, detail: detail, color: .controlAccentColor)
        visibleUntil = Date().addingTimeInterval(4)
        update(presentation); showBubble()
    }
    static func dotImage(_ color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { _ in
            color.setFill(); NSBezierPath(ovalIn: NSRect(x: 1, y: 1, width: 8, height: 8)).fill(); return true
        }
        image.isTemplate = false
        return image
    }
}
