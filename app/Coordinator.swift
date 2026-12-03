import AppKit
import Foundation

final class RecoveryCoordinator {
    let service: UniversalControlService
    let log: EventLog
    let queue = DispatchQueue(label: "UCGuard.Work", qos: .utility)
    var onChange: ((String, Bool) -> Void)?
    var onHealth: ((Health) -> Void)?
    var onConnectionInvalidated: (() -> Void)?
    var onNotice: ((String, String) -> Void)?
    var onCompanionState: ((String) -> Void)?
    let diagnostics = DiagnosticCollector()
    private var companionProbeRunning = false
    private var companionProbe: CompanionClient?
    private var lastCompanionSummary: String?
    private(set) var busy = false
    private var wakeGeneration = 0
    private var pendingWake: DispatchWorkItem?
    private var sleeping = false
    private var sleepEpoch = 0
    private let sleepLock = NSLock()
    private var observers: [NSObjectProtocol] = []
    private var checking = false
    private var minimumEvidenceDate: Date?
    var companionEnabled = true
    private var automaticPolicy = AutomaticRecoveryPolicy()
    private var savedAutomaticState: Data?
    private var screensAsleep = false
    private var sessionActive = true
    private var screenLocked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    private var lockObservers: [NSObjectProtocol] = []
    private var automaticFlowActive = false
    private var pendingEdgeIntent: Date?
    private var reverseIntentGate = ReverseIntentGate()
    private var automaticStateURL: URL { log.folder.appendingPathComponent("automatic-recovery.json") }
    var automaticEnabled = false {
        didSet {
            if !automaticEnabled && automaticFlowActive { cancelRecovery() }
            automaticPolicy.suspend(now: Date()); saveAutomaticState()
        }
    }

    init(service: UniversalControlService, log: EventLog) {
        self.service = service; self.log = log
        if let data = try? Data(contentsOf: automaticStateURL),
           let value = try? JSONDecoder().decode(AutomaticRecoveryPolicy.self, from: data) {
            automaticPolicy = value
        }
        automaticPolicy.suspend(now: Date())
        let monitor = NSWorkspace.shared.notificationCenter
        observers.append(monitor.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.wakeGeneration += 1; self.pendingWake?.cancel()
            self.sleepLock.lock(); self.sleeping = true; self.sleepEpoch += 1; self.sleepLock.unlock()
            self.log.write("willSleep")
            self.minimumEvidenceDate = Date(); self.onConnectionInvalidated?()
            self.automaticPolicy.suspend(now: Date()); self.saveAutomaticState()
        })
        observers.append(monitor.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.sleepLock.lock(); self.sleeping = false; self.sleepLock.unlock()
            self.minimumEvidenceDate = Date(); self.onConnectionInvalidated?()
            self.automaticPolicy.suspend(now: Date()); self.saveAutomaticState()
            self.wakeGeneration += 1
            let generation = self.wakeGeneration
            self.pendingWake?.cancel(); self.log.write("didWake", ["checkDelaySeconds": 5, "automaticRepairEnabled": self.automaticEnabled])
            let item = DispatchWorkItem { [weak self] in
                guard let self, generation == self.wakeGeneration else { return }
                self.check(reason: "wake+5s")
            }
            self.pendingWake = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: item)
        })
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(monitor.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                if name == NSWorkspace.screensDidSleepNotification { self.screensAsleep = true }
                else { self.sessionActive = false }
                self.cancelRecovery()
                self.automaticPolicy.suspend(now: Date()); self.saveAutomaticState()
            })
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(monitor.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                if name == NSWorkspace.screensDidWakeNotification { self.screensAsleep = false }
                else { self.sessionActive = true }
                self.automaticPolicy.suspend(now: Date()); self.saveAutomaticState()
            })
        }
        for locked in [true, false] {
            let name = Notification.Name(locked ? "com.apple.screenIsLocked" : "com.apple.screenIsUnlocked")
            lockObservers.append(DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.screenLocked = locked
                self.cancelRecovery()
                self.automaticPolicy.suspend(now: Date()); self.saveAutomaticState()
            })
        }
    }
    deinit {
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        lockObservers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
    }
    private func isSleeping() -> Bool {
        sleepLock.lock(); defer { sleepLock.unlock() }; return sleeping
    }
    func cancelRecovery() {
        sleepLock.lock(); sleepEpoch += 1; sleepLock.unlock()
    }
    private func saveAutomaticState() {
        do {
            let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(automaticPolicy)
            guard data != savedAutomaticState else { return }
            try data.write(to: automaticStateURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: automaticStateURL.path)
            savedAutomaticState = data
        } catch { log.write("automaticStateSaveFailed", ["error": error.localizedDescription]) }
    }
    func automaticTick() {
        guard automaticEnabled, !busy, !checking, !isSleeping(), !screensAsleep, !screenLocked, sessionActive else { return }
        check(reason: "automaticMonitor")
    }
    func checkCompanion() {
        guard companionEnabled, !busy, !companionProbeRunning, !isSleeping(), !screensAsleep, !screenLocked, sessionActive else { return }
        let file = log.folder.appendingPathComponent("companion-pair.json")
        guard let pair = try? CompanionPair.read(file) else { publishCompanion("未配对 Air 助手"); return }
        companionProbeRunning = true
        let sent = Date(), client = CompanionClient(pair: pair, kind: "status")
        companionProbe = client
        client.recover(cancelled: { [weak self] in self?.isSleeping() != false }) { [weak self] outcome in
            DispatchQueue.main.async {
                guard let self else { return }
                self.companionProbeRunning = false; self.companionProbe = nil
                guard (try? CompanionPair.read(file).id) == pair.id else { self.publishCompanion("配对已变更，等待重新检查"); return }
                switch outcome {
                case .observed(let message):
                    if let payload = message.payload, let state = try? JSONDecoder().decode(CompanionStatus.self, from: payload),
                       state.pids.count <= 16, state.version.count < 32 {
                        let offset = state.capturedAt.timeIntervalSince(sent.addingTimeInterval(Date().timeIntervalSince(sent) / 2))
                        self.publishCompanion(state.disabled ? "Air 助手在线 · 通用控制关闭" : "Air 助手在线 · v" + state.version)
                        self.log.write("companionClockSample", ["roundTripSeconds": Date().timeIntervalSince(sent), "approximateOffsetSeconds": offset])
                    } else { self.publishCompanion("Air 助手状态无效") }
                case .unsupported: self.publishCompanion("Air 助手需更新 · 恢复仍可用")
                default: self.publishCompanion("Air 助手暂未响应")
                }
            }
        }
    }
    private func publishCompanion(_ text: String) {
        if text != lastCompanionSummary { log.write("companionPresenceChanged", ["state": text]); lastCompanionSummary = text }
        onCompanionState?(text)
    }
    var canObserveEdge: Bool {
        automaticEnabled && availableForInputIntent
    }
    var availableForInputIntent: Bool {
        !busy && !isSleeping() && !screensAsleep && !screenLocked && sessionActive
    }
    func acceptAirIntent(since: Date) -> RecoveryRequestReply {
        let decision = reverseIntentGate.assess(since: since, now: Date(), available: canObserveEdge,
                                              budgetAllows: automaticPolicy.allowsEdgeIntent(now: Date()))
        if decision == .reject {
            return RecoveryRequestReply(accepted: false, detail: "mini 暂停自动恢复或仍在观察，请使用 mini 的手动恢复。")
        }
        if decision == .duplicate {
            return RecoveryRequestReply(accepted: true, detail: "mini 已收到上一条请求，请稍候。")
        }
        log.write("airEdgeIntentAccepted")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.recoverFromEdgeIntent(since: since) }
        return RecoveryRequestReply(accepted: true, detail: "mini 已接收，将检查并协调两端恢复。")
    }
    func recoverFromEdgeIntent(since: Date) {
        guard canObserveEdge, automaticPolicy.allowsEdgeIntent(now: Date()) else { return }
        if checking { pendingEdgeIntent = since; return }
        checking = true
        queue.async {
            let health = try? self.service.check()
            DispatchQueue.main.async {
                self.checking = false
                guard self.canObserveEdge, let health, health.evidenceReadable, !health.disabled,
                      health.activityAt.map({ $0 >= since }) != true,
                      self.automaticPolicy.allowsEdgeIntent(now: Date()) else { return }
                self.log.write("edgeIntentRecovery", ["source": "repeatedPushOrSustainedMotion"])
                self.restart(reason: "automaticEdgeIntent")
            }
        }
    }
    private func observeAutomatic(_ health: Health) {
        guard automaticEnabled, !busy, !checking, !isSleeping(), !screensAsleep, !screenLocked, sessionActive else { return }
        let previousTarget = automaticPolicy.target
        let decision = automaticPolicy.evaluate(health, now: Date())
        if automaticPolicy.target != previousTarget {
            log.write("automaticTargetLearned", ["target": automaticPolicy.target ?? "", "source": "inputActivity"])
        }
        saveAutomaticState()
        switch decision {
        case .none: break
        case .paused:
            log.write("automaticRecoveryPaused", ["attempts": automaticPolicy.attempts])
            notice("自动重连已暂停", "连续恢复后仍失联。请检查 Air 是否唤醒；手动恢复仍可随时使用。")
        case .recover:
            log.write("automaticRecoveryTriggered", ["cause": health.pids.isEmpty ? "serviceMissing" : "explicitPeerFailure"])
            restart(reason: "automaticDisconnect")
        }
    }
    func check(reason: String = "manual") {
        guard !busy, !checking, !isSleeping() else { return }
        checking = true
        let background = reason == "hover" || reason == "automaticMonitor"
        if !background { busy = true; onChange?("正在检查…", true) }
        let since = minimumEvidenceDate
        sleepLock.lock(); let epoch = sleepEpoch; sleepLock.unlock()
        queue.async {
            do {
                let health = try self.service.check(since: since)
                if reason != "automaticMonitor" {
                    self.log.write("healthCheck", ["reason": reason, "pids": health.pids, "recentActivity": health.recentActivity, "explanation": health.explanation])
                }
                DispatchQueue.main.async {
                    self.checking = false
                    if !background { self.busy = false }
                    self.sleepLock.lock(); let valid = !self.sleeping && self.sleepEpoch == epoch; self.sleepLock.unlock()
                    guard !self.busy else { return }
                    guard valid else {
                        self.onConnectionInvalidated?(); self.onChange?("暂时无法确认连接", false); return
                    }
                    self.onHealth?(health)
                    self.onChange?(health.title, false)
                    self.observeAutomatic(health)
                    if let pending = self.pendingEdgeIntent {
                        self.pendingEdgeIntent = nil
                        if Date().timeIntervalSince(pending) < 15 { self.recoverFromEdgeIntent(since: pending) }
                    }
                }
            } catch {
                self.log.write("checkFailed", ["error": error.localizedDescription])
                DispatchQueue.main.async {
                    self.checking = false
                    if !background { self.busy = false }
                    if !self.busy { self.onConnectionInvalidated?(); self.onChange?("检查失败", false) }
                }
            }
        }
    }
    func restart(reason: String = "manual", useCompanion: Bool = true, cancellation: @escaping () -> Bool = { false }, incidentID: UUID? = nil, diagnosticEnd: Date? = nil, completion: ((Result<Health, Error>) -> Void)? = nil) {
        func reject(_ message: String) {
            if let completion { completion(.failure(UCError.message(message))) }
            else { notice("未执行恢复", message) }
        }
        guard !busy else { reject("另一个检查或恢复正在进行，请稍后再试。"); return }
        guard !isSleeping() else { reject("电脑正在睡眠，暂不重启连接服务。"); return }
        sleepLock.lock(); let epoch = sleepEpoch; sleepLock.unlock()
        if automaticEnabled {
            automaticPolicy.recoveryStarted(now: Date(), automatic: reason.hasPrefix("automatic")); saveAutomaticState()
        }
        busy = true; onChange?("正在恢复连接…", true)
        pendingEdgeIntent = nil
        automaticFlowActive = reason.hasPrefix("automatic")
        onConnectionInvalidated?()
        log.write("manualRecoveryStarted", ["reason": reason, "layoutWrite": false, "otherServicesRestarted": false, "networkChanged": false])
        queue.async {
            do {
                let cancelled = {
                    self.sleepLock.lock(); defer { self.sleepLock.unlock() }
                    return self.sleeping || self.sleepEpoch != epoch || cancellation()
                }
                var companion: CompanionOutcome = .localOnly("未设置配套助手。")
                let incident = incidentID ?? UUID(), windowEnd = diagnosticEnd ?? Date()
                self.log.write("incidentStarted", ["id": incident.uuidString, "reason": reason, "windowEnd": ISO8601DateFormatter().string(from: windowEnd)])
                do {
                    let role = self.companionEnabled ? "mini" : "Air"
                    let existing = self.log.folder.appendingPathComponent("incidents/" + incident.uuidString + "/air-before.json")
                    if self.companionEnabled || !FileManager.default.fileExists(atPath: existing.path) {
                        let snapshot = try self.diagnostics.capture(incident: incident, end: windowEnd, role: role)
                        try IncidentFiles.save(snapshot, incident: incident, name: role.lowercased() + "-before", log: self.log)
                    }
                } catch { self.log.write("incidentLocalReadFailed", ["id": incident.uuidString, "error": error.localizedDescription]) }
                let pairURL = self.log.folder.appendingPathComponent("companion-pair.json")
                if useCompanion, self.companionEnabled, FileManager.default.fileExists(atPath: pairURL.path) {
                    do {
                        let pair = try CompanionPair.read(pairURL)
                        let diagnostic = CompanionClient(pair: pair, kind: "diagnose", incident: incident, requestedEnd: windowEnd).recoverBlocking(cancelled: cancelled)
                        if case .observed(let message) = diagnostic, let payload = message.payload {
                            do {
                                let snapshot = try JSONDecoder().decode(DiagnosticSnapshot.self, from: payload)
                                try snapshot.validate(incident: incident, end: windowEnd)
                                try IncidentFiles.save(snapshot, incident: incident, name: "air-before", log: self.log)
                                self.log.write("incidentRemoteSaved", ["id": incident.uuidString])
                            } catch { self.log.write("incidentRemoteInvalid", ["id": incident.uuidString]) }
                        } else {
                            self.log.write("incidentRemoteMissing", ["id": incident.uuidString, "reason": diagnostic.detail])
                        }
                        DispatchQueue.main.async { self.onChange?("正在联系 Air 配套助手…", true) }
                        companion = CompanionClient(pair: pair, incident: incident, requestedEnd: windowEnd).recoverBlocking(cancelled: cancelled)
                    } catch { companion = .localOnly("配对信息不可用，使用本机恢复。") }
                }
                self.log.write("companionAttemptFinished", ["detail": companion.detail])
                DispatchQueue.main.async { self.onChange?("正在恢复本机连接…", true) }
                let health = try self.service.restart(cancelled: cancelled)
                try? IncidentFiles.save(["result": "servicesRestarted", "connectionVerified": "false", "companion": companion.detail], incident: incident, name: self.companionEnabled ? "mini-result" : "air-result", log: self.log)
                DispatchQueue.main.async {
                    self.minimumEvidenceDate = health.activityAt ?? Date()
                    self.automaticFlowActive = false
                    self.automaticPolicy.recoveryFinished(now: Date()); self.saveAutomaticState()
                    self.busy = false; self.onHealth?(health); self.onChange?(health.title, false)
                    if let completion { completion(.success(health)) }
                }
            } catch {
                self.log.write("recoveryFailed", ["error": error.localizedDescription])
                DispatchQueue.main.async {
                    self.minimumEvidenceDate = Date()
                    self.automaticFlowActive = false
                    self.automaticPolicy.recoveryFinished(now: Date()); self.saveAutomaticState()
                    self.busy = false; self.onChange?("恢复未完成", false)
                    if let completion { completion(.failure(error)) }
                    else if !self.isSleeping() { self.notice("恢复未完成", error.localizedDescription) }
                }
            }
        }
    }
    func saveLayout() {
        guard !busy else { return }
        busy = true; onChange?("正在保存布局…", true)
        queue.async {
            do {
                _ = try LayoutManager(log: self.log).save()
                DispatchQueue.main.async {
                    self.busy = false; self.onChange?("布局快照已保存", false)
                    self.notice("布局快照已保存", "保存位置已记入日志，可从“查看日志”找到。")
                }
            } catch {
                self.log.write("layoutSaveFailed", ["error": error.localizedDescription])
                DispatchQueue.main.async { self.busy = false; self.onChange?("保存失败", false); self.notice("保存失败", error.localizedDescription) }
            }
        }
    }
    func notice(_ title: String, _ message: String) {
        onNotice?(title, message)
    }
}
