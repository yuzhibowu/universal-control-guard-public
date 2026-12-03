import AppKit

/// macOS owns the eligible-device picker. A service restart is a retry,
/// never evidence that a particular device was discovered or connected.
final class ConnectionGuide: NSObject, NSWindowDelegate {
    private let coordinator: RecoveryCoordinator
    private let log: EventLog
    private let window: NSWindow
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private let refresh = NSButton(title: "重新发现并选择…", target: nil, action: nil)
    private var refreshing = false

    init(coordinator: RecoveryCoordinator, log: EventLog) {
        self.coordinator = coordinator; self.log = log
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 540),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "连接新电脑"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let heading = label("发现附近的 Mac", size: 23, weight: .semibold)
        let explanation = label("新电脑没有出现在列表里？重新发现会重启本机通用控制服务，现有连接会短暂停顿。", size: 13)
        let prerequisites = label("两台电脑需登录同一 Apple 账户，保持唤醒并解锁，打开 Wi-Fi、蓝牙和接力。", size: 12)
        prerequisites.textColor = .secondaryLabelColor

        refresh.target = self; refresh.action = #selector(rediscover)
        refresh.bezelStyle = .rounded
        let choose = NSButton(title: "直接选择电脑…", target: self, action: #selector(chooseComputer))
        choose.bezelStyle = .rounded
        let buttons = NSStackView(views: [refresh, choose])
        buttons.orientation = .horizontal; buttons.spacing = 10
        let pickerHelp = label("在“显示器”右上角点 +，在“连接键盘和鼠标至”下面选择新电脑的名称。设备列表由 macOS 提供。", size: 12)
        pickerHelp.textColor = .secondaryLabelColor
        feedback.font = .systemFont(ofSize: 12)
        feedback.textColor = .secondaryLabelColor

        let divider = NSBox(); divider.boxType = .separator
        let arrangementTitle = label("沿用上下排列", size: 15, weight: .semibold)
        let diagram = VerticalArrangementView()
        diagram.heightAnchor.constraint(equalToConstant: 112).isActive = true
        let arrangementHelp = label("连接后，在“显示器”点“排列”，将新电脑拖到本机下方，再点“完成”。首次连接新电脑需要手动设置这个位置。", size: 12)
        let arrange = NSButton(title: "打开排列设置…", target: self, action: #selector(arrangeComputer))
        arrange.bezelStyle = .rounded

        let stack = NSStackView(views: [heading, explanation, prerequisites, buttons, pickerHelp,
                                      feedback, divider, arrangementTitle, diagram, arrangementHelp, arrange])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = window.contentView!
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 26),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -26),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 26),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20)
        ])
        for view in [explanation, prerequisites, pickerHelp, feedback, divider, diagram, arrangementHelp] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }
    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        return field
    }
    func show() {
        setBusy(coordinator.busy)
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    func setBusy(_ busy: Bool) { refresh.isEnabled = !busy && !refreshing }

    @objc private func rediscover() {
        refreshing = true; refresh.isEnabled = false
        feedback.stringValue = "正在重启连接服务，请稍候…"
        log.write("nearbyDiscoveryRetryRequested", ["targetBound": false, "layoutWrite": false])
        coordinator.restart(reason: "nearbyDiscoveryRetry", useCompanion: false, completion: { [weak self] result in
            guard let self else { return }
            self.refreshing = false; self.setBusy(self.coordinator.busy)
            switch result {
            case .success:
                self.feedback.stringValue = "连接服务已重启，请在系统列表中选择电脑；发现结果仍需确认。"
                self.openDisplays(purpose: "chooseAfterDiscoveryRetry")
            case .failure(let error):
                self.feedback.stringValue = error.localizedDescription
            }
        })
    }
    @objc private func chooseComputer() { openDisplays(purpose: "chooseNearbyComputer") }
    @objc private func arrangeComputer() { openDisplays(purpose: "arrangeVertically") }

    private func openDisplays(purpose: String) {
        let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!
        let opened = NSWorkspace.shared.open(url)
        log.write("displaySettingsRequested", ["purpose": purpose, "openAccepted": opened, "deviceConnectionVerified": false])
        if !opened { feedback.stringValue = "未能打开显示器设置。请在系统设置中选择“显示器”。" }
    }
}

private final class VerticalArrangementView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let width: CGFloat = 180, height: CGFloat = 42
        let left = (bounds.width - width) / 2
        for (y, title) in [(CGFloat(64), "本机 · 上"), (CGFloat(8), "新电脑 · 下")] {
            let rect = NSRect(x: left, y: y, width: width, height: height)
            NSColor.controlBackgroundColor.setFill()
            let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
            path.fill(); NSColor.separatorColor.setStroke(); path.stroke()
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.labelColor
            ]
            let text = title as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
        }
    }
    override func accessibilityLabel() -> String? { "上下排列：本机在上，新电脑在下" }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .image }
}
