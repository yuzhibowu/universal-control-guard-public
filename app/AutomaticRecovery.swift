import Foundation

/// A remembered input target plus explicit new failures, never silence alone.
/// Runs on the main queue; the coordinator owns process and sleep protection.
struct AutomaticRecoveryPolicy: Codable {
    enum Decision: Equatable {
        case none
        case recover
        case paused
    }
    private(set) var target: String?
    private(set) var lastActivity: Date?
    private(set) var attempts = 0
    private var lastAttempt: Date?
    private var handledThrough: Date?
    private var pendingSince: Date?
    private var stableSince: Date?
    private var unresolvedFailure: Date?
    private var pauseReported = false
    private var eligibleAfter = Date.distantPast
    private var observationBoundary = Date.distantPast

    mutating func suspend(now: Date, grace: TimeInterval = 15) {
        pendingSince = nil; stableSince = nil; unresolvedFailure = nil
        observationBoundary = now
        eligibleAfter = max(eligibleAfter, now.addingTimeInterval(grace))
    }
    mutating func recoveryStarted(now: Date, automatic: Bool) {
        if automatic { attempts += 1 }
        lastAttempt = now; handledThrough = now
        pendingSince = nil; stableSince = nil; unresolvedFailure = nil
    }
    mutating func recoveryFinished(now: Date) {
        // Ignore the deliberate disconnect caused by this repair on both Macs.
        handledThrough = now; pendingSince = nil; unresolvedFailure = nil
        eligibleAfter = now.addingTimeInterval(60)
    }
    func allowsEdgeIntent(now: Date) -> Bool {
        guard target != nil, let lastActivity else { return false }
        return now >= eligibleAfter && attempts < 3 && now >= lastActivity && now.timeIntervalSince(lastActivity) < 7 * 86400
    }
    mutating func evaluate(_ health: Health, now: Date) -> Decision {
        guard !health.disabled, health.evidenceReadable else {
            pendingSince = nil; stableSince = nil; return .none
        }
        if let newest = health.peers.filter({
            guard let date = $0.activityAt else { return false }
            return date <= now && now.timeIntervalSince(date) < ConnectionEvidence.freshness
        }).max(by: { $0.activityAt! < $1.activityAt! }), let date = newest.activityAt,
           date > (lastActivity ?? .distantPast) {
            if target != newest.peer {
                target = newest.peer; attempts = 0; pauseReported = false
                pendingSince = nil; stableSince = nil; unresolvedFailure = nil
            }
            lastActivity = date
        }
        guard let target, let lastActivity, now >= lastActivity,
              now.timeIntervalSince(lastActivity) < 7 * 86400 else {
            pendingSince = nil; return .none
        }
        let peer = health.peers.first { $0.peer == target }
        let failure = peer?.failureAt
        let boundary = max(observationBoundary, handledThrough ?? .distantPast)
        let failed = failure.map {
            $0 > boundary && $0 <= now && now.timeIntervalSince($0) < ConnectionEvidence.freshness &&
            $0 >= (peer?.activityAt ?? lastActivity)
        } ?? false
        if failed { unresolvedFailure = failure }
        if let failure = unresolvedFailure, lastActivity > failure { unresolvedFailure = nil }
        if let failure = unresolvedFailure, now.timeIntervalSince(failure) >= 300 { unresolvedFailure = nil }
        let missing = health.pids.isEmpty
        if unresolvedFailure == nil && !missing {
            pendingSince = nil
            // A real new crossing, followed by 60 seconds without failure,
            // rearms the automatic budget. A fresh PID alone never rearms it.
            if lastActivity > (lastAttempt ?? .distantPast), lastActivity > observationBoundary {
                if stableSince == nil { stableSince = now }
                if now.timeIntervalSince(stableSince!) >= 60 {
                    attempts = 0; pauseReported = false
                }
            }
            return .none
        }
        stableSince = nil
        guard now >= eligibleAfter else { pendingSince = nil; return .none }
        if pendingSince == nil { pendingSince = now; return .none }
        guard now.timeIntervalSince(pendingSince!) >= 8 else { return .none }
        guard attempts < 3 else {
            if !pauseReported { pauseReported = true; return .paused }
            return .none
        }
        return .recover
    }
}
