import AppKit

enum CompanionPackage {
    static func export(pair: CompanionPair, helper: URL, destination: URL) throws {
        try pair.validate()
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw UCError.message("目标文件夹已存在，请选择一个新位置。")
        }
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try manager.copyItem(at: helper, to: destination.appendingPathComponent("结界配套助手.app"))
            try pair.save(destination.appendingPathComponent("Air配对.ucpair"))
            let instructions = """
            这是与 \(pair.hostName) 配套的 Air 助手。

            1. 把整个文件夹传到 Air，解压后双击“结界配套助手.app”。
            2. 确认窗口中的主机是 \(pair.hostName)，点击“启用配套”。
               若没有自动读到配对文件，选择同一文件夹里的“Air配对.ucpair”。
            3. 如 macOS 询问局域网访问，允许助手访问。
            4. 保持助手运行，在 mini 的“结界”菜单点击“恢复连接”。

            配对完成后可把助手 App 移入 Air 的“应用程序”，再从那里打开。
            需要重启后自动运行时，可在 Air 的“系统设置 → 通用 → 登录项”添加这个 App。
            助手只处理通用控制服务恢复，关闭的通用控制开关仍需在系统设置中开启。
            两台电脑需能通过局域网互相访问。助手不可达时 mini 自动执行本机恢复。
            上下排列沿用系统保存的位置；当前没有自动纠正排列的功能。

            配对文件包含授权信息，请只传给自己的 Air，不要公开上传。
            配套助手尚未完成开发者分发签名；若系统阻止打开，请使用系统的正常审核流程。
            """
            try instructions.write(to: destination.appendingPathComponent("使用说明.txt"), atomically: true, encoding: .utf8)
        } catch {
            // Keep partial output for inspection; never remove a user-selected folder.
            throw error
        }
    }
}

final class CompanionSetup: NSObject {
    private let log: EventLog
    private let helperRole: Bool
    private let onUpdate: () -> Void
    private let notice: (String, String) -> Void
    private let window: NSWindow
    private let descriptionField = NSTextField(wrappingLabelWithString: "")
    private let resultField = NSTextField(wrappingLabelWithString: "")
    private let primary = NSButton(title: "", target: nil, action: nil)
    private var candidate: CompanionPair?
    var pairURL: URL { log.folder.appendingPathComponent("companion-pair.json") }
    init(log: EventLog, helperRole: Bool, onUpdate: @escaping () -> Void, notice: @escaping (String, String) -> Void) {
        self.log = log; self.helperRole = helperRole; self.onUpdate = onUpdate; self.notice = notice
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 330),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = helperRole ? "Air 配套设置" : "设置 Air 配套助手"
        window.isReleasedWhenClosed = false
        let title = NSTextField(labelWithString: helperRole ? "配合 mini 恢复连接" : "让 Air 配合 mini 恢复连接")
        title.font = .systemFont(ofSize: 21, weight: .semibold)
        descriptionField.font = .systemFont(ofSize: 13)
        resultField.font = .systemFont(ofSize: 12); resultField.textColor = .secondaryLabelColor
        primary.title = helperRole ? "启用配套" : "导出 Air 配套包…"
        primary.target = self; primary.action = #selector(performPrimary); primary.bezelStyle = .rounded
        let secondary = NSButton(title: helperRole ? "选择配对文件…" : "取消当前配对", target: self,
                                 action: helperRole ? #selector(selectPair) : #selector(unpair))
        secondary.bezelStyle = .rounded
        let buttons = NSStackView(views: [primary, secondary]); buttons.spacing = 10
        let leave = NSButton(title: "停用配套", target: self, action: #selector(unpair)); leave.bezelStyle = .rounded
        let views: [NSView] = helperRole ? [title, descriptionField, buttons, leave, resultField] : [title, descriptionField, buttons, resultField]
        let stack = NSStackView(views: views)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 24)
        ])
        descriptionField.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        resultField.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    func show() {
        candidate = try? CompanionPair.read(pairURL)
        if helperRole, candidate == nil {
            candidate = try? CompanionPair.read(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Air配对.ucpair"))
        }
        refresh()
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
    }
    private func refresh() {
        if helperRole {
            descriptionField.stringValue = candidate.map { "主控电脑：\($0.hostName)\n启用后，接受这台主机发来的通用控制恢复请求。两台电脑需能通过局域网互相访问。" }
                ?? "先选择 mini 发来的配对文件，再启用配套。之后只需在 mini 点击恢复连接，Air 会自动配合。"
            primary.isEnabled = candidate != nil
        } else {
            descriptionField.stringValue = "将配套包传到 Air，启用其中的助手。以后点击这里的“恢复连接”会优先协调两端；助手未响应时，自动恢复本机。" +
                (candidate != nil ? "\n已建立配对；再次导出沿用当前配对。" : "\n当前未配对，本机恢复仍可使用。")
        }
    }
    @objc private func selectPair() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.directoryURL = Bundle.main.bundleURL.deletingLastPathComponent()
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do { self.candidate = try CompanionPair.read(url); self.resultField.stringValue = "请确认主控名称，再点击“启用配套”。"; self.refresh() }
            catch { self.resultField.stringValue = error.localizedDescription }
        }
    }
    @objc private func performPrimary() {
        if helperRole {
            guard let candidate else { return }
            do {
                try candidate.save(pairURL); onUpdate(); window.orderOut(nil)
                notice("配套已启用", "将配合 \(candidate.hostName) 恢复连接。")
            } catch { resultField.stringValue = error.localizedDescription }
            return
        }
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Air结界配套包"
        panel.title = "保存 Air 配套包文件夹"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                guard let helper = Bundle.main.resourceURL?.appendingPathComponent("结界配套助手.app") else { throw UCError.message("找不到配套助手。") }
                let pair = try self.candidate ?? CompanionPair.create()
                try CompanionPackage.export(pair: pair, helper: helper, destination: url)
                try pair.save(self.pairURL); self.candidate = pair; self.onUpdate(); self.refresh()
                self.resultField.stringValue = "已保存。把整个文件夹传到 Air，并按其中的使用说明启用助手。"
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { self.resultField.stringValue = error.localizedDescription }
        }
    }
    @objc private func unpair() {
        do {
            if FileManager.default.fileExists(atPath: pairURL.path) { try FileManager.default.removeItem(at: pairURL) }
            candidate = nil; onUpdate(); refresh(); resultField.stringValue = "已停用配套。mini 仍可执行本机恢复。"
            log.write("companionUnpaired")
        } catch { resultField.stringValue = error.localizedDescription }
    }
}
