// Bounded, read-only NSWorkspace wake experiment. No repair or preference writes.
import AppKit
import Foundation
import OSLog

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: UCWakeProbe /absolute/new-output.ndjson\n", stderr)
    exit(64)
}
let destination = URL(fileURLWithPath: CommandLine.arguments[1])
guard !FileManager.default.fileExists(atPath: destination.path) else {
    fputs("Refusing to overwrite existing evidence\n", stderr)
    exit(73)
}
// Use the actual AppKit application lifecycle for workspace notifications.
let application = NSApplication.shared
application.setActivationPolicy(.accessory)
FileManager.default.createFile(atPath: destination.path, contents: nil,
                              attributes: [.posixPermissions: 0o600])
let output = try FileHandle(forWritingTo: destination)
let origin = Date()
let monitor = NSWorkspace.shared.notificationCenter
var observers: [NSObjectProtocol] = []
var generation = 0
let writer = DispatchQueue(label: "UCWakeResearch.Writer")
let samples = DispatchQueue(label: "UCWakeResearch.Samples", qos: .utility)

func record(_ event: String, _ details: [String: Any] = [:]) {
    var value = details
    value["event"] = event
    value["time"] = ISO8601DateFormatter().string(from: Date())
    writer.sync {
        if let bytes = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            output.write(bytes)
            output.write(Data([10]))
            output.synchronizeFile()
        }
    }
    print(event)
    fflush(stdout)
}

func readProcess() -> [String: Any] {
    let process = Process()
    let pipe = Pipe()
    let errors = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    process.arguments = ["-u", String(getuid()), "-x", "UniversalControl"]
    process.standardOutput = pipe
    process.standardError = errors
    do {
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let error = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ["exitCode": process.terminationStatus,
                "pids": String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init),
                "stderr": String(decoding: error, as: UTF8.self)]
    } catch {
        return ["error": error.localizedDescription]
    }
}

func sample(since wake: Date, planned: Int) {
    var details: [String: Any] = ["plannedDelaySeconds": planned,
                                 "actualDelaySeconds": Date().timeIntervalSince(wake),
                                 "process": readProcess(),
                                 "connectionConclusion": "Unverified; correlate with user pointer test"]
    do {
        let store = try OSLogStore.local()
        let position = store.position(date: wake)
        let predicate = NSPredicate(format: "subsystem == %@", "com.apple.universalcontrol")
        let entries = try store.getEntries(at: position, matching: predicate)
        var records: [[String: Any]] = []
        for case let entry as OSLogEntryLog in entries where entry.date >= wake {
            // Keep UC evidence, including ordinary idle exits. Do not classify
            // disconnected input focus as a failed cross-device connection.
            if ["SYNC", "CONN", "EVNT", "LINK", "PEER", "IOPM", "sleep"].contains(entry.category) {
                records.append(["time": ISO8601DateFormatter().string(from: entry.date),
                                "category": entry.category, "message": entry.composedMessage])
            }
        }
        details["ucEvents"] = records
    } catch {
        details["logReadError"] = error.localizedDescription
    }
    record("wakeSample", details)
}

observers.append(monitor.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
    generation += 1 // cancel samples belonging to a previous wake
    record("willSleepNotification")
})
observers.append(monitor.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
    generation += 1
    let current = generation
    let wake = Date()
    record("didWakeNotification")
    for delay in [2, 5, 8] {
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay)) {
            guard generation == current else { return }
            samples.async {
                sample(since: wake, planned: delay)
                if delay == 8 {
                    DispatchQueue.main.async {
                        guard generation == current else { return }
                        record("completedOneWakeExperiment")
                        exit(0)
                    }
                }
            }
        }
    }
})
observers.append(monitor.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
    record("screensDidWakeNotification", ["countsAsSystemWake": false])
})
observers.append(monitor.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { _ in
    record("sessionDidBecomeActiveNotification")
})
record("monitorReady", ["pid": getpid(), "readOnly": true, "timeoutSeconds": 600, "appKitLifecycle": true,
                        "startedAt": ISO8601DateFormatter().string(from: origin)])
DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(600)) {
    record("timeoutNoCompletedWake")
    exit(2)
}
application.run()
