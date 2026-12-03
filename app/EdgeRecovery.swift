import AppKit

struct EdgePushDetector {
    private var armed = false
    private var entries: [Date] = []
    private(set) var startedAt: Date?
    private var pressureStart: Date?
    private var lastMotion: Date?
    mutating func reset() { armed = false; entries = []; startedAt = nil; pressureStart = nil; lastMotion = nil }
    mutating func sample(distance: CGFloat, allowed: Bool, now: Date, motion: Bool = false) -> Date? {
        guard allowed else { reset(); return nil }
        if distance >= 0 && distance <= 5 && motion {
            if lastMotion == nil || now.timeIntervalSince(lastMotion!) > 0.4 { pressureStart = now }
            lastMotion = now
            if let start = pressureStart, now.timeIntervalSince(start) >= 1.2 {
                reset(); return start
            }
        } else {
            pressureStart = nil; lastMotion = nil
        }
        entries.removeAll { now.timeIntervalSince($0) > 10 }
        if entries.isEmpty { startedAt = nil }
        if distance >= 12 { armed = true }
        guard distance >= 0, distance <= 5, armed else { return nil }
        armed = false
        if startedAt == nil { startedAt = now }
        entries.append(now)
        guard entries.count >= 4 else { return nil }
        let start = startedAt!; reset(); return start
    }
}

final class EdgeRecoveryMonitor {
    enum Edge { case bottom, top }
    private var detector = EdgePushDetector()
    private var timer: Timer?
    private var previousX: CGFloat?
    private var previousMoveCount: UInt32?
    init(edge: Edge = .bottom, allowed: @escaping () -> Bool, request: @escaping (Date) -> Void) {
        timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            guard let self, let screen = NSScreen.screens.first else { return }
            let point = NSEvent.mouseLocation
            let count = CGEventSource.counterForEventType(.combinedSessionState, eventType: .mouseMoved)
            let motion = self.previousMoveCount.map { $0 != count } == true &&
                self.previousX.map { abs($0 - point.x) < 3 } == true
            self.previousMoveCount = count; self.previousX = point.x
            // Exclude a real display directly below this display, and any drag.
            let hasDisplayBelow = NSScreen.screens.dropFirst().contains {
                abs((edge == .bottom ? $0.frame.maxY - screen.frame.minY : $0.frame.minY - screen.frame.maxY)) < 4 &&
                min($0.frame.maxX, screen.frame.maxX) > max($0.frame.minX, screen.frame.minX)
            }
            let inside = point.x > screen.frame.minX + 30 && point.x < screen.frame.maxX - 30 && point.y >= screen.frame.minY && point.y <= screen.frame.maxY
            let distance = edge == .bottom ? point.y - screen.frame.minY : screen.frame.maxY - point.y
            if let start = self.detector.sample(distance: distance,
                allowed: allowed() && inside && !hasDisplayBelow && NSEvent.pressedMouseButtons == 0, now: Date(), motion: motion) {
                request(start)
            }
        }
        timer?.tolerance = 0.03
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }
    deinit { timer?.invalidate() }
}
