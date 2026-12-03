import AppKit
import Foundation

@main
enum ConnectionEvidenceChecks {
    static func main() {
        let now = Date(timeIntervalSince1970: 1000)
        precondition(ConnectionStatusUI.instancesRespond(to: NSSelectorFromString("mouseEntered:")))
        precondition(ConnectionStatusUI.instancesRespond(to: NSSelectorFromString("mouseExited:")))
        func signal(_ age: Double, pid: Int32 = 10, category: String = "EVNT", message: String = "IDS P2P AAAAAAAA/BBBB: Target Ready: edge=bottom") -> ConnectionLogSignal {
            ConnectionLogSignal(date: now.addingTimeInterval(-age), pid: pid, category: category, message: message)
        }
        func activity(_ values: [ConnectionLogSignal], since: Date? = nil) -> Date? {
            ConnectionEvidence.latestActivity(values, pids: [10], now: now, since: since)
        }
        precondition(activity([signal(1, pid: 9)]) == nil, "A previous UC instance cannot make the new instance green")
        precondition(activity([signal(1, category: "CONN", message: "IDS AAAAAAAA: Connected")]) == nil, "Transport connected alone is insufficient")
        precondition(activity([signal(30), signal(-1)]) == nil, "Expired and future events are rejected")
        precondition(activity([signal(2)], since: now.addingTimeInterval(-1)) == nil, "Pre-wake activity is rejected")
        precondition(activity([signal(20), signal(3), signal(12)]) == now.addingTimeInterval(-3), "Out-of-order logs use the newest signal")
        let returnedToLocal = signal(1, category: "CONN", message: "IDS AAAAAAAA: Disconnected (connectionControllerPeerCoordinatorDeactivated)")
        precondition(activity([signal(2), returnedToLocal]) != nil, "A normal local return does not erase recent successful input evidence")
        let lost = signal(1, category: "DISC", message: "IDS AAAAAAAA: Device Unavailable")
        let failed = signal(1, category: "CONN", message: "IDS AAAAAAAA: Connection Failure: NSOSStatusErrorDomain (-6723)")
        let syncLost = signal(1, category: "SYNC", message: "IDS AAAAAAAA: Device Unavailable")
        let syncFailed = signal(1, category: "SYNC", message: "IDS AAAAAAAA/SYNC: Synchronization Failure: NSOSStatusErrorDomain (-6723)")
        precondition(activity([signal(8), lost]) == nil, "A peer becoming unavailable must clear that peer's green indication")
        precondition(activity([failed, signal(8)]) == nil, "An explicit connection failure invalidates activity even with unordered logs")
        precondition(activity([signal(2.3), syncLost]) == nil, "Actual SYNC loss 1.3 seconds after input must clear green")
        precondition(activity([syncFailed, signal(8)]) == nil, "Synchronization failure also invalidates that peer's activity")
        precondition(activity([syncLost, signal(0.5)]) != nil, "New input restores green after SYNC loss")
        precondition(activity([signal(8), signal(1, category: "SYNC", message: "IDS CCCCCCCC/SYNC: Synchronization Failure")]) != nil,
                     "Synchronization failure of a different peer cannot erase current peer activity")
        precondition(activity([lost, signal(0.5)]) != nil, "New successful input restores green after a failure")
        precondition(activity([signal(8), signal(1, category: "DISC", message: "IDS CCCCCCCC: Device Unavailable")]) != nil,
                     "Failure of another peer cannot erase a successful peer's activity")
        precondition(activity([signal(8), signal(1, pid: 9, category: "DISC", message: "IDS AAAAAAAA: Device Unavailable")]) != nil,
                     "A previous UC process cannot invalidate current activity")
        precondition(activity([signal(1), failed]) == nil, "Failure takes precedence at an equal timestamp")
        let failure = ConnectionEvidence.evaluate([signal(8), lost], pids: [10], now: now)
        precondition(failure.failureAt == lost.date && failure.activityAt == nil)
        precondition(activity([signal(1, message: "Connected Devices IDS: []")]) == nil, "An empty input-session set cannot prove current disconnection")
        let green = Health(pids: [10], recentActivity: true, explanation: "fixture", activityAt: now.addingTimeInterval(-2))
        precondition(ConnectionStatusPresentation.make(health: green, operation: nil, now: now).title == "已连接")
        precondition(ConnectionStatusPresentation.make(health: green, operation: nil, now: now.addingTimeInterval(30)).title == "暂时无法确认连接", "Green expires even without new log entries")
        let unknown = ConnectionStatusPresentation.make(health: Health(pids: [10], recentActivity: false, explanation: "fixture"), operation: nil, now: now)
        precondition(unknown.color == .secondaryLabelColor, "A running process is not sufficient for green")
        let disabled = Health(pids: [10], recentActivity: false, explanation: "设置关闭", disabled: true)
        precondition(ConnectionStatusPresentation.make(health: disabled, operation: nil, now: now).color == .systemRed)
        let unavailable = Health(pids: [10], recentActivity: false, explanation: "fixture", failureAt: lost.date)
        precondition(ConnectionStatusPresentation.make(health: unavailable, operation: nil, now: now).detail.contains("连接失败"))
        precondition(ConnectionStatusPresentation.make(health: green, operation: "正在恢复连接…", now: now).color == .systemOrange)
        print("Passed: PID scope, peer-specific failure, reconnection, event meaning, time order, freshness, sleep boundary, normal local return, unknown and busy presentation")
    }
}
