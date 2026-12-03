import Foundation

struct ReverseIntentGate {
    enum Decision: Equatable { case start, duplicate, reject }
    private var lastAccepted: Date?
    mutating func assess(since: Date, now: Date, available: Bool, budgetAllows: Bool) -> Decision {
        guard abs(now.timeIntervalSince(since)) < 20, available, budgetAllows else { return .reject }
        if let lastAccepted, now.timeIntervalSince(lastAccepted) >= 0, now.timeIntervalSince(lastAccepted) < 5 { return .duplicate }
        lastAccepted = now
        return .start
    }
}
