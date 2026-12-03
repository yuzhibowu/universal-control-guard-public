import AppKit

// A colored handshake stays recognizable at menu-bar size in either appearance.
// The application icon remains the separately packaged AppIcon.icns.
enum BarrierMark {
    static func image(connected: Bool = false) -> NSImage {
        let verticalOffset = 2 / (NSScreen.main?.backingScaleFactor ?? 2)
        let image = NSImage(size: NSSize(width: 22, height: 20), flipped: false) { bounds in
            if !connected {
                NSColor.black.setStroke()
                let path = NSBezierPath()
                path.lineWidth = 1.25; path.lineJoinStyle = .round; path.lineCapStyle = .round
                func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: y + verticalOffset) }
                path.move(to: point(1, 13)); path.line(to: point(5, 16)); path.line(to: point(9, 15))
                path.line(to: point(12, 16)); path.line(to: point(17, 14)); path.line(to: point(21, 12))
                path.move(to: point(1, 13)); path.line(to: point(4, 7)); path.line(to: point(7, 6))
                path.move(to: point(21, 12)); path.line(to: point(18, 7)); path.line(to: point(16, 7))
                path.move(to: point(17, 14)); path.line(to: point(12, 14)); path.line(to: point(9, 11))
                path.curve(to: point(11, 10), controlPoint1: point(8, 9), controlPoint2: point(10, 9))
                path.line(to: point(13, 12)); path.line(to: point(18, 8))
                path.curve(to: point(16, 6), controlPoint1: point(19, 7), controlPoint2: point(18, 5))
                path.line(to: point(12, 9)); path.move(to: point(16, 6)); path.line(to: point(14, 4))
                path.line(to: point(10, 7)); path.move(to: point(14, 4)); path.line(to: point(12, 3))
                path.line(to: point(7, 6)); path.line(to: point(6, 8))
                path.stroke(); return true
            }
            let font = NSFont(name: "Apple Color Emoji", size: 19) ?? NSFont.systemFont(ofSize: 19)
            let symbol = NSAttributedString(string: "🤝", attributes: [.font: font])
            let size = symbol.size()
            symbol.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2 + verticalOffset))
            return true
        }
        image.isTemplate = !connected
        image.accessibilityDescription = "通用控制结界，握手"
        return image
    }
}
