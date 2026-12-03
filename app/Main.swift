import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate {
    let log: EventLog
    let coordinator: RecoveryCoordinator
    var statusItem: NSStatusItem!
    let status = NSMenuItem(title: "正在检查…", action: nil, keyEquivalent: "")
    var actions: [NSMenuItem] = []
    var connectionGuide: ConnectionGuide?
    var connectionStatus: ConnectionStatusUI?
    var health: Health?
    var operation: String?
    var statusTimer: Timer?
    var lastStatusCheck = Date.distantPast
    let helperRole = Bundle.main.bundleIdentifier == "local.ucguard.companion"
    var companionSetup: CompanionSetup?
    var companionServer: CompanionServer?
    var companionState = "尚未配对 mini"
    var companionObservers: [NSObjectProtocol] = []
    var companionGeneration = 0
    var automaticTimer: Timer?
    var automaticItem: NSMenuItem?
    var recoveryHotKey: RecoveryHotKey?
    var edgeMonitor: EdgeRecoveryMonitor?
    var iconConnected: Bool?
    var reverseClient: CompanionClient?
    var reverseRequestRunning = false
    var nextReverseRequest = Date.distantPast
    var companionTimer: Timer?
    var companionSummary = "Air 助手待检查"
    init(log: EventLog) {
        self.log = log
        coordinator = RecoveryCoordinator(service: UniversalControlService(log: log), log: log)
        super.init()
        coordinator.companionEnabled = !helperRole
        coordinator.automaticEnabled = !helperRole && (UserDefaults.standard.object(forKey: "automaticRecoveryEnabled") as? Bool ?? true)
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: 28)
        statusItem.button?.image = BarrierMark.image()
        let menu = NSMenu()
        menu.autoenablesItems = false
        status.target = self; status.action = #selector(showConnectionStatus)
        status.isEnabled = true
        menu.addItem(status)
        menu.addItem(.separator())
        if helperRole {
            add("配套设置…", #selector(showCompanionSetup), menu, tracked: false)
            add("查看日志", #selector(showLogs), menu, tracked: false)
        } else {
        let restore = add("恢复连接", #selector(forceRestart), menu)
        restore.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        restore.toolTip = "优先协调配套助手；助手不可达时执行本机恢复。\n鼠标消失时可按 Control + Option + Command + R。"
        restore.keyEquivalent = "r"; restore.keyEquivalentModifierMask = [.control, .option, .command]
        let discover = add("连接新电脑…", #selector(connectNewComputer), menu)
        discover.image = NSImage(systemSymbolName: "laptopcomputer", accessibilityDescription: nil)
        add("查看日志", #selector(showLogs), menu, tracked: false)

        let more = NSMenu(title: "更多")
        more.autoenablesItems = false
        let automatic = add("断开后自动重连", #selector(toggleAutomaticRecovery), more, tracked: false)
        automatic.state = coordinator.automaticEnabled ? .on : .off
        automatic.toolTip = "确认使用过的电脑失联后自动恢复；无活动、睡眠或锁屏时不会盲目重启。"
        automaticItem = automatic
        add("设置 Air 配套助手…", #selector(showCompanionSetup), more, tracked: false)
        add("查看双机诊断", #selector(showIncidents), more, tracked: false)
        add("检查连接状态", #selector(checkConnection), more)
        add("保存布局快照…", #selector(saveLayout), more)
        more.addItem(.separator())
        add("查看验证报告", #selector(showReport), more, tracked: false)
        add("在访达中显示 App", #selector(revealApp), more, tracked: false)
        let moreItem = NSMenuItem(title: "更多", action: nil, keyEquivalent: "")
        moreItem.submenu = more; menu.addItem(moreItem)
        }
        menu.addItem(.separator()); add("退出", #selector(quit), menu, tracked: false)
        statusItem.menu = menu
        if let button = statusItem.button {
            let display = ConnectionStatusUI(button: button, menuItem: status)
            connectionStatus = display; menu.delegate = display
            display.onHover = { [weak self] in self?.refreshStatus(reason: "hover") }
        }
        coordinator.onHealth = { [weak self] value in
            self?.health = value; self?.updateStatus()
        }
        coordinator.onConnectionInvalidated = { [weak self] in
            self?.health = nil; self?.connectionStatus?.hide(); self?.updateStatus()
        }
        coordinator.onNotice = { [weak self] title, message in
            self?.connectionStatus?.announce(title, detail: message)
        }
        coordinator.onCompanionState = { [weak self] text in self?.companionSummary = text; self?.updateStatus() }
        coordinator.onChange = { [weak self] text, busy in
            self?.operation = busy ? text : nil
            self?.updateStatus()
            self?.actions.forEach { $0.isEnabled = !busy }
            self?.connectionGuide?.setBusy(busy)
        }
        log.write("appStarted", ["pid": getpid(), "automaticRepair": coordinator.automaticEnabled, "layoutRestoreEnabled": false])
        coordinator.check(reason: "startup")
        do {
            reloadCompanion()
            let center = NSWorkspace.shared.notificationCenter
            companionObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                self?.reverseClient?.cancel()
                self?.companionGeneration += 1
                self?.companionServer?.stop(); self?.companionServer = nil
                self?.companionState = "电脑睡眠，配套暂停"
            })
            companionObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.reloadCompanion()
            })
            if helperRole, !FileManager.default.fileExists(atPath: log.folder.appendingPathComponent("companion-pair.json").path) { showCompanionSetup() }
        }
        statusTimer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.updateStatus()
        }
        statusTimer?.tolerance = 0.5
        if let statusTimer { RunLoop.main.add(statusTimer, forMode: .common) }
        if !helperRole {
            companionTimer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.coordinator.checkCompanion() }
            companionTimer?.tolerance = 2
            if let companionTimer { RunLoop.main.add(companionTimer, forMode: .common) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.coordinator.checkCompanion() }
            edgeMonitor = EdgeRecoveryMonitor(allowed: { [weak self] in self?.coordinator.canObserveEdge == true },
                request: { [weak self] date in self?.coordinator.recoverFromEdgeIntent(since: date) })
            do {
                recoveryHotKey = try RecoveryHotKey { [weak self] in
                    self?.log.write("keyboardRecoveryRequested")
                    self?.coordinator.restart(reason: "keyboard")
                }
                log.write("recoveryHotKeyRegistered", ["shortcut": "Control+Option+Command+R"])
            } catch {
                log.write("recoveryHotKeyFailed", ["error": error.localizedDescription])
                coordinator.notice("恢复快捷键未启用", "快捷键可能被占用，请用菜单“恢复连接”。")
            }
            automaticTimer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.coordinator.automaticTick() }
            automaticTimer?.tolerance = 0.25
            if let automaticTimer { RunLoop.main.add(automaticTimer, forMode: .common) }
        } else {
            automaticTimer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                guard let self, self.coordinator.availableForInputIntent else { return }
                self.coordinator.check(reason: "automaticMonitor")
            }
            automaticTimer?.tolerance = 0.25
            if let automaticTimer { RunLoop.main.add(automaticTimer, forMode: .common) }
            edgeMonitor = EdgeRecoveryMonitor(edge: .top, allowed: { [weak self] in
                guard let self else { return false }
                return self.coordinator.availableForInputIntent && !self.reverseRequestRunning && Date() >= self.nextReverseRequest && self.companionServer != nil
            }, request: { [weak self] date in self?.requestMiniRecovery(since: date) })
        }
        if CommandLine.arguments.contains("--connection-guide") { connectNewComputer() }
    }
    @discardableResult
    func add(_ title: String, _ action: Selector, _ menu: NSMenu, tracked: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self; menu.addItem(item)
        if tracked { actions.append(item) }
        return item
    }
    @objc func checkConnection() { coordinator.check() }
    @objc func forceRestart() { coordinator.restart() }
    @objc func toggleAutomaticRecovery() {
        coordinator.automaticEnabled.toggle()
        UserDefaults.standard.set(coordinator.automaticEnabled, forKey: "automaticRecoveryEnabled")
        automaticItem?.state = coordinator.automaticEnabled ? .on : .off
        log.write("automaticRecoverySettingChanged", ["enabled": coordinator.automaticEnabled])
        coordinator.notice(coordinator.automaticEnabled ? "自动重连已开启" : "自动重连已关闭",
                           coordinator.automaticEnabled ? "确认失联后自动恢复，手动按钮仍可随时使用。" : "需要恢复时，请点击菜单中的“恢复连接”。")
    }
    func updateStatus() {
        let presentation = ConnectionStatusPresentation.make(health: health, operation: operation)
        let connected = operation == nil && health?.disabled != true && health?.pids.isEmpty == false &&
            health?.recentActivity == true && health?.activityAt.map { $0 <= Date() && Date().timeIntervalSince($0) < ConnectionEvidence.freshness } == true
        if iconConnected != connected {
            statusItem?.button?.image = BarrierMark.image(connected: connected)
            iconConnected = connected
            log.write("connectionIconChanged", ["colored": connected])
        }
        if helperRole, operation == nil {
            connectionStatus?.update(ConnectionStatusPresentation(title: presentation.title,
                detail: presentation.detail + "\n" + companionState, color: presentation.color))
            return
        }
        connectionStatus?.update(ConnectionStatusPresentation(title: presentation.title,
            detail: presentation.detail + "\n" + companionSummary, color: presentation.color))
    }
    func refreshStatus(reason: String) {
        guard Date().timeIntervalSince(lastStatusCheck) >= 5, !coordinator.busy else { return }
        lastStatusCheck = Date(); coordinator.check(reason: reason)
    }
    @objc func showConnectionStatus() { connectionStatus?.showForMoment() }
    @objc func showCompanionSetup() {
        if companionSetup == nil {
            companionSetup = CompanionSetup(log: log, helperRole: helperRole,
                onUpdate: { [weak self] in self?.reloadCompanion() },
                notice: { [weak self] title, detail in self?.coordinator.notice(title, detail) })
        }
        companionSetup?.show()
    }
    func reloadCompanion() {
        reverseClient?.cancel(); reverseClient = nil; reverseRequestRunning = false
        coordinator.cancelRecovery()
        companionGeneration += 1
        let generation = companionGeneration
        companionServer?.stop(); companionServer = nil
        guard let pair = try? CompanionPair.read(log.folder.appendingPathComponent("companion-pair.json")) else {
            companionState = "尚未配对 mini"; updateStatus(); return
        }
        if !helperRole {
            let server = CompanionServer(pair: pair, recover: { _, _, completion in
                completion(.failure(UCError.message("mini 仅接收恢复请求，不接受远端直接重启。")))
            }, inspect: { [weak self] request, completion in
                DispatchQueue.main.async {
                    guard let self, generation == self.companionGeneration, request.kind == "requestRecovery", let since = request.requestedEnd else {
                        completion(.failure(UCError.message("恢复请求不完整或配对已变更。"))); return
                    }
                    do { completion(.success(try JSONEncoder().encode(self.coordinator.acceptAirIntent(since: since)))) }
                    catch { completion(.failure(error)) }
                }
            }, capabilities: "requestRecovery", status: { [weak self] text in
                self?.log.write("hostRequestListener", ["state": text])
            })
            do { try server.start(serviceName: pair.hostServiceName); companionServer = server }
            catch { coordinator.notice("Air 请求入口未启动", error.localizedDescription) }
            return
        }
        let server = CompanionServer(pair: pair, recover: { [weak self] request, cancelled, completion in
            DispatchQueue.main.async {
                guard let self else { completion(.failure(UCError.message("助手正在退出。"))); return }
                guard !cancelled(), generation == self.companionGeneration else { completion(.failure(UCError.message("配套请求已取消。"))); return }
                self.coordinator.restart(reason: "pairedMini", useCompanion: false, cancellation: cancelled, incidentID: request.incident, diagnosticEnd: request.requestedEnd) { result in
                    completion(result.map { _ in () })
                }
            }
        }, inspect: { [weak self] request, completion in
            guard let self else { completion(.failure(UCError.message("助手正在退出。"))); return }
            self.coordinator.queue.async {
                do {
                    if request.kind == "status" {
                        completion(.success(try JSONEncoder().encode(CompanionStatus.read())))
                    } else if request.kind == "diagnose", let incident = request.incident, let end = request.requestedEnd {
                        let snapshot = try self.coordinator.diagnostics.capture(incident: incident, end: end, role: "Air")
                        try IncidentFiles.save(snapshot, incident: incident, name: "air-before", log: self.log)
                        completion(.success(try JSONEncoder().encode(snapshot)))
                    } else { throw UCError.message("诊断请求不完整。") }
                } catch { completion(.failure(error)) }
            }
        }, status: { [weak self] text in
            DispatchQueue.main.async {
                guard let self, generation == self.companionGeneration else { return }
                self.companionState = text; self.updateStatus()
            }
        })
        do { try server.start(); companionServer = server }
        catch { companionState = "配套未启动：" + error.localizedDescription; updateStatus() }
    }
    func requestMiniRecovery(since: Date) {
        guard !reverseRequestRunning, coordinator.availableForInputIntent, Date() >= nextReverseRequest,
              let pair = try? CompanionPair.read(log.folder.appendingPathComponent("companion-pair.json")) else { return }
        reverseRequestRunning = true
        let generation = companionGeneration
        coordinator.queue.async {
            let health = try? self.coordinator.service.check()
            DispatchQueue.main.async {
                guard generation == self.companionGeneration, self.coordinator.availableForInputIntent,
                      let health, health.evidenceReadable, !health.disabled,
                      health.activityAt.map({ $0 >= since }) != true else { self.reverseRequestRunning = false; return }
                let client = CompanionClient(pair: pair, kind: "requestRecovery", requestedEnd: since, targetHost: true)
                self.reverseClient = client
                self.log.write("airTopEdgeRequestSent")
                client.recover(cancelled: { false }) { outcome in
                    DispatchQueue.main.async {
                        self.reverseClient = nil; self.reverseRequestRunning = false
                        guard generation == self.companionGeneration else { return }
                        let accepted: Bool, detail: String
                        if case .observed(let message) = outcome, let payload = message.payload,
                           let reply = try? JSONDecoder().decode(RecoveryRequestReply.self, from: payload) {
                            accepted = reply.accepted; detail = reply.detail
                        } else { accepted = false; detail = "mini 未响应或需要更新，请使用 mini 的键盘恢复快捷键。" }
                        self.nextReverseRequest = Date().addingTimeInterval(accepted ? 60 : 5)
                        self.log.write("airTopEdgeRequestResult", ["accepted": accepted, "detail": detail])
                        if !accepted { self.coordinator.notice("请求未执行", detail) }
                    }
                }
            }
        }
    }
    @objc func connectNewComputer() {
        if connectionGuide == nil { connectionGuide = ConnectionGuide(coordinator: coordinator, log: log) }
        connectionGuide?.show()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showConnectionStatus(); return true
    }
    @objc func saveLayout() { coordinator.saveLayout() }
    @objc func showLogs() { NSWorkspace.shared.open(log.file) }
    @objc func showIncidents() {
        let folder = log.folder.appendingPathComponent("incidents", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            NSWorkspace.shared.open(folder)
        } catch { coordinator.notice("无法打开诊断", error.localizedDescription) }
    }
    @objc func showReport() {
        if let resources = Bundle.main.resourceURL {
            NSWorkspace.shared.open(resources.appendingPathComponent("research/可行性报告.md"))
        }
    }
    @objc func revealApp() { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
    @objc func quit() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) {
        reverseClient?.cancel()
        companionServer?.stop(); statusTimer?.invalidate(); automaticTimer?.invalidate()
        companionTimer?.invalidate()
        recoveryHotKey = nil
        edgeMonitor = nil
        companionObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        log.write("appExited")
    }
}

@main
struct UCGuardMain {
    static func main() {
        let arguments = CommandLine.arguments
        let root: URL
        if let index = arguments.firstIndex(of: "--data-root") {
            guard arguments.indices.contains(index + 1), arguments[index + 1].hasPrefix("/") else {
                fputs("--data-root requires an absolute directory\n", stderr); exit(64)
            }
            root = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        } else {
            root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(Bundle.main.bundleIdentifier == "local.ucguard.companion" ? "结界配套助手" : "通用控制结界", isDirectory: true)
        }
        do {
            let log = try EventLog(root: root)
            if arguments.contains("--capture-diagnostic") {
                let incident = UUID()
                let snapshot = try DiagnosticCollector().capture(incident: incident, end: Date(), role: "mini")
                try IncidentFiles.save(snapshot, incident: incident, name: "mini-before", log: log)
                print("Read-only diagnostic saved: " + log.folder.appendingPathComponent("incidents/" + incident.uuidString).path)
                return
            }
            if let index = arguments.firstIndex(of: "--export-companion") {
                guard arguments.indices.contains(index + 1), arguments[index + 1].hasPrefix("/"),
                      let helper = Bundle.main.resourceURL?.appendingPathComponent("结界配套助手.app") else {
                    throw UCError.message("需要配套包的绝对保存路径。")
                }
                let pairURL = log.folder.appendingPathComponent("companion-pair.json")
                let pair = FileManager.default.fileExists(atPath: pairURL.path) ? try CompanionPair.read(pairURL) : try CompanionPair.create()
                try CompanionPackage.export(pair: pair, helper: helper, destination: URL(fileURLWithPath: arguments[index + 1]))
                try pair.save(pairURL); print("Air 配套包已保存。"); return
            }
            if CommandLine.arguments.contains("--diagnose") {
                let service = UniversalControlService(log: log)
                let health = try service.check()
                let value: [String: Any] = ["pids": health.pids, "title": health.title, "explanation": health.explanation,
                                          "recentActivity": health.recentActivity,
                                          "disabled": health.disabled,
                                          "activityAt": health.activityAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
                                          "failureAt": health.failureAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
                                          "readOnly": true, "layoutRestoreEnabled": false]
                print(String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
                return
            }
            if CommandLine.arguments.contains("--self-check") || CommandLine.arguments.contains("--policy-check") {
                let started = Date()
                do {
                    _ = try Commands.run("/bin/sleep", ["5"], timeout: 0.05)
                    fatalError("Command timeout was not enforced")
                } catch {
                    precondition(Date().timeIntervalSince(started) < 2)
                }
                print("Owned subprocess timeout is bounded")
                return
            }
            if CommandLine.arguments.contains("--save-snapshot") {
                print(try LayoutManager(log: log).save().path)
                return
            }
            // File lock is released by the OS even after a crash. Prevent two
            // menu agents from running overlapping repair flows.
            let instanceLock = open(log.folder.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR, 0o600)
            guard instanceLock >= 0, flock(instanceLock, LOCK_EX | LOCK_NB) == 0 else {
                if instanceLock >= 0 { close(instanceLock) }
                fputs("UCGuard is already running, or the instance lock is unavailable\n", stderr)
                exit(1)
            }
            defer { close(instanceLock) }
            let application = NSApplication.shared
            let delegate = AppDelegate(log: log)
            application.delegate = delegate
            withExtendedLifetime(delegate) { application.run() }
        } catch { fputs("UCGuard: \(error.localizedDescription)\n", stderr); exit(1) }
    }
}
