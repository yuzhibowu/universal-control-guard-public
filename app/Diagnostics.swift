import Foundation
import OSLog

struct CompanionStatus: Codable {
    let capturedAt: Date
    let version: String
    let system: String
    let pids: [Int32]
    let disabled: Bool
    static func read() throws -> Self {
        let result = try Commands.run("/usr/bin/pgrep", ["-u", String(getuid()), "-x", "UniversalControl"], timeout: 1)
        guard [0, 1].contains(result.code) else { throw UCError.message("无法读取连接服务状态。") }
        return Self(capturedAt: Date(), version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "test",
                    system: ProcessInfo.processInfo.operatingSystemVersionString,
                    pids: result.output.split(separator: "\n").compactMap { Int32($0) }, disabled: UniversalControlService.isDisabled())
    }
}
struct DiagnosticSignal: Codable {
    let at: Date
    let pid: Int32
    let stage: String
    let event: String
}
struct DiagnosticSnapshot: Codable {
    let incident: UUID
    let role: String
    let requestedEnd: Date
    let status: CompanionStatus
    let signals: [DiagnosticSignal]
    let truncated: Bool
    let error: String?
    func validate(incident: UUID, end: Date) throws {
        guard self.incident == incident, abs(requestedEnd.timeIntervalSince(end)) < 0.001,
              signals.count <= 24, role == "Air", status.pids.count <= 16,
              signals.allSatisfy({ $0.at <= end && $0.at >= end.addingTimeInterval(-120) && $0.event.count < 60 && $0.stage.count < 10 }) else {
            throw UCError.message("Air 诊断编号、时间窗口或内容不符。")
        }
    }
}

/// Records selected connection markers, never the raw log message or input text.
final class DiagnosticCollector {
    private let lock = NSLock()
    private var reading = false
    static func classify(category: String, message: String) -> String? {
        guard ["EVNT", "CONN", "SYNC", "DISC", "PEER", "LINK"].contains(category) else { return nil }
        if message.contains("Target Ready") { return "inputReady" }
        if message.contains("Synchronization Failure") { return "syncFailure" }
        if message.contains("Connection Failure") { return "connectionFailure" }
        if message.contains("Device Unavailable") { return "deviceUnavailable" }
        if message.contains("Device Available") { return "deviceAvailable" }
        if message.contains("Received Request"), message.contains("Connect") { return "connectRequestReceived" }
        if message.contains("Send Request: Connect") { return "connectRequestSent" }
        if message.contains("Disconnected") { return "sessionEnded" }
        if message.contains(": Connected") { return "sessionConnected" }
        return nil
    }
    func capture(incident: UUID, end: Date, role: String) throws -> DiagnosticSnapshot {
        guard abs(Date().timeIntervalSince(end)) < 300 else { throw UCError.message("两端时钟或诊断时间窗口不一致。") }
        let status = try CompanionStatus.read()
        lock.lock()
        guard !reading else { lock.unlock(); throw UCError.message("上一轮诊断仍在读取，跳过重复采集。") }
        reading = true; lock.unlock()
        let box = DiagnosticResultBox(), done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            defer { self.lock.lock(); self.reading = false; self.lock.unlock(); done.signal() }
            let result: DiagnosticSnapshot
            do {
                let deadline = Date().addingTimeInterval(2.5)
                let store = try OSLogStore.local()
                let entries = try store.getEntries(at: store.position(date: end.addingTimeInterval(-120)),
                    matching: NSPredicate(format: "subsystem == %@", "com.apple.universalcontrol"))
                var signals: [DiagnosticSignal] = [], count = 0, truncated = false
                for case let entry as OSLogEntryLog in entries {
                    count += 1
                    if Date() >= deadline || count > 20000 { truncated = true; break }
                    guard entry.date <= end else { break }
                    guard entry.date >= end.addingTimeInterval(-120),
                          let kind = Self.classify(category: entry.category, message: entry.composedMessage) else { continue }
                    signals.append(DiagnosticSignal(at: entry.date, pid: entry.processIdentifier, stage: entry.category, event: kind))
                    if signals.count > 24 { signals.removeFirst(); truncated = true }
                }
                result = DiagnosticSnapshot(incident: incident, role: role, requestedEnd: end, status: status,
                                             signals: signals, truncated: truncated, error: nil)
            } catch {
                result = DiagnosticSnapshot(incident: incident, role: role, requestedEnd: end, status: status,
                                             signals: [], truncated: false, error: "系统连接日志不可读。")
            }
            box.set(result)
        }
        if done.wait(timeout: .now() + 3) == .success, let value = box.get() { return value }
        return DiagnosticSnapshot(incident: incident, role: role, requestedEnd: end, status: status,
                                  signals: [], truncated: true, error: "读取超过三秒，未返回完整连接记录。")
    }
}
private final class DiagnosticResultBox {
    private let lock = NSLock()
    private var value: DiagnosticSnapshot?
    func set(_ value: DiagnosticSnapshot) { lock.lock(); self.value = value; lock.unlock() }
    func get() -> DiagnosticSnapshot? { lock.lock(); defer { lock.unlock() }; return value }
}

enum IncidentFiles {
    static func save<T: Encodable>(_ value: T, incident: UUID, name: String, log: EventLog) throws {
        let folder = log.folder.appendingPathComponent("incidents/" + incident.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
        let file = folder.appendingPathComponent(name + ".json")
        try encoder.encode(value).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
