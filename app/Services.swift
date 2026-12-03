import AppKit
import CryptoKit
import Foundation
import OSLog

struct CommandResult {
    let code: Int32
    let output: String
    let error: String
}

enum UCError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

enum Commands {
    static func run(_ executable: String, _ arguments: [String], timeout: Double = 8) throws -> CommandResult {
        let process = Process()
        let output = Pipe(), error = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = error
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 1) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            throw UCError.message("命令超时：\(URL(fileURLWithPath: executable).lastPathComponent)")
        }
        return CommandResult(code: process.terminationStatus,
                             output: String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                             error: String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }
}

final class EventLog {
    let folder: URL
    let file: URL
    private let lock = NSLock()
    init(root: URL) throws {
        folder = root.appendingPathComponent("runtime", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        file = folder.appendingPathComponent("app.ndjson")
    }
    func write(_ event: String, _ details: [String: Any] = [:]) {
        lock.lock(); defer { lock.unlock() }
        do {
            if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 5_000_000 {
                let previous = folder.appendingPathComponent("app.previous.ndjson")
                try? FileManager.default.removeItem(at: previous)
                try FileManager.default.moveItem(at: file, to: previous)
            }
            if !FileManager.default.fileExists(atPath: file.path) {
                FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            var value = details
            value["event"] = event
            value["time"] = ISO8601DateFormatter().string(from: Date())
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]))
            try handle.write(contentsOf: Data([10]))
        } catch { NSLog("UC log error: %@", error.localizedDescription) }
    }
}

struct Health {
    let pids: [Int32]
    let recentActivity: Bool
    let explanation: String
    var activityAt: Date? = nil
    var failureAt: Date? = nil
    var disabled: Bool = false
    var peers: [PeerConnectionEvidence] = []
    var evidenceReadable: Bool = false
    var title: String {
        if disabled { return "本机通用控制已关闭" }
        if pids.isEmpty { return "连接服务未运行" }
        return recentActivity ? "已连接" : "暂时无法确认连接"
    }
}

final class UniversalControlService {
    static let executable = "/System/Library/CoreServices/UniversalControl.app/Contents/MacOS/UniversalControl"
    let log: EventLog
    private let logLock = NSLock()
    private var logReadInFlight = false
    init(log: EventLog) { self.log = log }

    func pids() throws -> [Int32] {
        let result = try Commands.run("/usr/bin/pgrep", ["-u", String(getuid()), "-x", "UniversalControl"])
        guard [0, 1].contains(result.code) else { throw UCError.message("无法读取进程：\(result.error)") }
        return result.output.split(separator: "\n").compactMap { Int32($0) }
    }
    private func identity(_ pid: Int32) throws -> String? {
        let result = try Commands.run("/bin/ps", ["-p", String(pid), "-o", "uid=,lstart=,comm="])
        if result.code == 1 { return nil }
        guard result.code == 0 else { throw UCError.message("无法校验进程身份") }
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.split(whereSeparator: { $0.isWhitespace }).first == Substring(String(getuid())),
              text.hasSuffix(Self.executable) else { throw UCError.message("进程身份不符，停止恢复") }
        return text
    }
    func check(since: Date? = nil) throws -> Health {
        let running = try pids()
        if Self.isDisabled() {
            return Health(pids: running, recentActivity: false, explanation: "请在“显示器 → 高级”开启指针和键盘共享，并点“完成”。", disabled: true)
        }
        if running.isEmpty { return Health(pids: [], recentActivity: false, explanation: "当前用户的 UniversalControl 未运行", evidenceReadable: true) }
        logLock.lock()
        if logReadInFlight {
            logLock.unlock()
            return Health(pids: running, recentActivity: false, explanation: "系统日志仍在读取，当前连接待确认")
        }
        logReadInFlight = true; logLock.unlock()
        let completion = DispatchSemaphore(value: 0)
        let result = HealthResult()
        DispatchQueue.global(qos: .utility).async {
            result.set(self.readLogHealth(pids: running, since: since))
            self.logLock.lock(); self.logReadInFlight = false; self.logLock.unlock()
            completion.signal()
        }
        guard completion.wait(timeout: .now() + 3) == .success, let health = result.get() else {
            return Health(pids: running, recentActivity: false, explanation: "系统日志读取超过 3 秒；当前连接待确认")
        }
        guard try pids() == running else {
            return Health(pids: try pids(), recentActivity: false, explanation: "连接服务刚刚发生变化，请稍后确认。")
        }
        return health
    }
    private func readLogHealth(pids running: [Int32], since: Date?) -> Health {
        do {
            let now = Date()
            let store = try OSLogStore.local()
            let entries = try store.getEntries(at: store.position(date: now.addingTimeInterval(-30)),
                                              matching: NSPredicate(format: "subsystem == %@ AND (category == %@ OR category == %@ OR category == %@ OR category == %@)", "com.apple.universalcontrol", "EVNT", "CONN", "DISC", "SYNC"))
            var signals: [ConnectionLogSignal] = []
            for case let entry as OSLogEntryLog in entries where entry.date >= now.addingTimeInterval(-30) {
                signals.append(ConnectionLogSignal(date: entry.date, pid: entry.processIdentifier,
                                                   category: entry.category, message: entry.composedMessage))
            }
            let evidence = ConnectionEvidence.evaluate(signals, pids: running, now: now, since: since)
            let activity = evidence.activityAt
            return Health(pids: running, recentActivity: activity != nil,
                          explanation: activity != nil ? "最近检测到键鼠穿屏活动；这是近期连接记录。" :
                            (evidence.failureAt != nil ? "系统最近报告设备不可用或连接失败，当前连接待确认。" : "暂时没有新的穿屏记录；这不代表没有连接。"),
                          activityAt: activity, failureAt: evidence.failureAt, peers: evidence.peers, evidenceReadable: true)
        } catch {
            return Health(pids: running, recentActivity: false, explanation: "无法读取 UC 日志：\(error.localizedDescription)")
        }
    }
    func restart(cancelled: () -> Bool) throws -> Health {
        let flowDeadline = Date().addingTimeInterval(45)
        func guardAwake() throws {
            if cancelled() { throw UCError.message("恢复已取消：电脑睡眠或配套连接已结束。") }
            if Date() >= flowDeadline { throw UCError.message("恢复流程超时，停止后续动作") }
        }
        try guardAwake()
        if Self.isDisabled() {
            throw UCError.message("本机通用控制设置为关闭。请在“显示器 → 高级”开启指针和键盘共享，并点“完成”。")
        }
        let old = try pids()
        var identities: [Int32: String] = [:]
        // Validate every target before sending any signals.
        for pid in old { if let value = try identity(pid) { identities[pid] = value } }
        try guardAwake()
        for (pid, value) in identities {
            guard try identity(pid) == value else { continue }
            if kill(pid, SIGTERM) != 0 && errno != ESRCH { throw UCError.message("TERM 失败：\(errno)") }
            log.write("TERM", ["pid": pid])
        }
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            try guardAwake()
            if Set(try pids()).isDisjoint(with: identities.keys) { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        for (pid, value) in identities {
            try guardAwake()
            guard try identity(pid) == value else { continue }
            if kill(pid, SIGKILL) != 0 && errno != ESRCH { throw UCError.message("KILL 失败：\(errno)") }
            log.write("KILL_after_TERM_timeout", ["pid": pid])
        }
        let respawnDeadline = Date().addingTimeInterval(3)
        while Date() < respawnDeadline {
            try guardAwake()
            let current = try pids()
            if !current.isEmpty && Set(current).isDisjoint(with: identities.keys) { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        try guardAwake()
        if try pids().isEmpty {
            let result = try Commands.run("/usr/bin/open", ["-g", "/System/Library/CoreServices/UniversalControl.app"])
            guard result.code == 0 else { throw UCError.message("无法启动 UniversalControl：\(result.error)") }
            log.write("launchSystemUC")
        }
        for _ in 0..<25 { try guardAwake(); Thread.sleep(forTimeInterval: 0.2) }
        let health = try check()
        guard !health.pids.isEmpty, Set(health.pids).isDisjoint(with: identities.keys) else {
            throw UCError.message("未确认新的 UniversalControl 进程")
        }
        log.write("restartFinished", ["oldPIDs": old, "newPIDs": health.pids, "connectionVerified": false])
        return health
    }
    static func isDisabled() -> Bool {
        // Validated against the mini's actual off/on setting. On other OS versions
        // this remains a settings signal, not proof of a connection fault's cause.
        CFPreferencesSynchronize("com.apple.universalcontrol" as CFString, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        return (CFPreferencesCopyValue("Disable" as CFString, "com.apple.universalcontrol" as CFString,
                                kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? NSNumber)?.boolValue == true
    }
}

private final class HealthResult {
    private let lock = NSLock()
    private var value: Health?
    func set(_ value: Health) { lock.lock(); self.value = value; lock.unlock() }
    func get() -> Health? { lock.lock(); defer { lock.unlock() }; return value }
}

final class LayoutManager {
    let log: EventLog
    init(log: EventLog) { self.log = log }
    func save() throws -> URL {
        let exported = try Commands.run("/usr/bin/defaults", ["-currentHost", "export", "com.apple.universalcontrol", "-"])
        guard exported.code == 0 else { throw UCError.message("无法保存布局：\(exported.error)") }
        let data = Data(exported.output.utf8)
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["Configuration"] is Data else { throw UCError.message("未找到有效 UC 配置，未保存") }
        let folder = log.folder.appendingPathComponent("layouts/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let os = try Commands.run("/usr/bin/sw_vers", [])
        guard os.code == 0 else { throw UCError.message("无法记录系统版本") }
        let metadata: [String: Any] = ["schemaVersion": 1, "savedAt": ISO8601DateFormatter().string(from: Date()),
                                      "macOS": os.output, "userID": getuid(), "host": Host.current().localizedName ?? "Unknown",
                                      "sha256": SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                                      "restoreValidated": false, "expectedArrangement": "local Mac above; selected peer below; user verification required"]
        try data.write(to: folder.appendingPathComponent("UC-ByHost.plist"), options: .atomic)
        try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent("manifest.json"), options: .atomic)
        for name in ["UC-ByHost.plist", "manifest.json"] {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.appendingPathComponent(name).path)
        }
        log.write("layoutSnapshotSaved", ["folder": folder.path, "restoreValidated": false])
        return folder
    }
}
