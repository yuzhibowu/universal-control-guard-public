import Foundation

struct ConnectionLogSignal {
    let date: Date
    let pid: Int32
    let category: String
    let message: String
}

struct PeerConnectionEvidence {
    let peer: String
    var activityAt: Date?
    var failureAt: Date?
}

enum ConnectionEvidence {
    // This is recent input-session evidence, not a permanent peer-health flag.
    // A normal return to the local Mac can log Disconnected, so that event
    // alone must not invalidate a successfully observed crossing.
    static let freshness: TimeInterval = 30
    struct Result {
        let activityAt: Date?
        let failureAt: Date?
        let peers: [PeerConnectionEvidence]
    }
    private static let peerPattern = try! NSRegularExpression(pattern: "IDS (?:P2P )?([A-Fa-f0-9]{8})(?:/|:| )")
    private static func peer(in message: String) -> String? {
        let range = NSRange(message.startIndex..., in: message)
        guard let match = peerPattern.firstMatch(in: message, range: range),
              let token = Range(match.range(at: 1), in: message) else { return nil }
        return String(message[token]).uppercased()
    }
    private static func isFailure(_ signal: ConnectionLogSignal) -> Bool {
        (["DISC", "SYNC"].contains(signal.category) && signal.message.contains("Device Unavailable")) ||
        (signal.category == "CONN" && signal.message.contains("Connection Failure")) ||
        (signal.category == "SYNC" && signal.message.contains("Synchronization Failure"))
    }
    static func evaluate(_ signals: [ConnectionLogSignal], pids: [Int32], now: Date,
                         since: Date? = nil) -> Result {
        let relevant = signals.filter {
            pids.contains($0.pid) && $0.date <= now && now.timeIntervalSince($0.date) < freshness &&
            (since == nil || $0.date >= since!)
        }.sorted {
            if $0.date != $1.date { return $0.date < $1.date }
            // At equal timestamps, explicit failure takes precedence.
            return !isFailure($0) && isFailure($1)
        }
        var activities: [String: Date] = [:]
        var failureAt: Date?
        var peers: [String: PeerConnectionEvidence] = [:]
        for signal in relevant {
            guard let peer = peer(in: signal.message) else { continue }
            let key = "\(signal.pid):\(peer)"
            var evidence = peers[peer] ?? PeerConnectionEvidence(peer: peer)
            if isFailure(signal) {
                activities.removeValue(forKey: key)
                failureAt = signal.date
                evidence.failureAt = signal.date
            } else if signal.category == "EVNT" && signal.message.contains("Target Ready") {
                activities[key] = signal.date
                evidence.activityAt = signal.date
            }
            peers[peer] = evidence
        }
        return Result(activityAt: activities.values.max(), failureAt: failureAt, peers: Array(peers.values))
    }
    static func latestActivity(_ signals: [ConnectionLogSignal], pids: [Int32], now: Date,
                               since: Date? = nil) -> Date? {
        evaluate(signals, pids: pids, now: now, since: since).activityAt
    }
}
