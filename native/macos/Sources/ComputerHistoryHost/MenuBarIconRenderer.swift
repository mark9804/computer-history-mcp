import AppKit
import HostCore

@MainActor
enum MenuBarIconRenderer {
    static func image(for badge: HostBadgeState) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            let primaryAlpha: CGFloat = (badge == .idle) ? 0.65 : 1.0
            NSColor.black.withAlphaComponent(primaryAlpha).setStroke()
            NSColor.black.withAlphaComponent(primaryAlpha).setFill()

            // Outer rounded monitor/history frame.
            let frameRect = NSRect(x: 2.0, y: 3.5, width: 14.0, height: 11.5)
            let framePath = NSBezierPath(roundedRect: frameRect, xRadius: 2.6, yRadius: 2.6)
            framePath.lineWidth = 1.5
            framePath.stroke()

            // Clock/history hands inside the frame.
            let hands = NSBezierPath()
            hands.lineWidth = 1.4
            hands.lineCapStyle = .round
            hands.lineJoinStyle = .round
            hands.move(to: NSPoint(x: 9.0, y: 12.2))
            hands.line(to: NSPoint(x: 9.0, y: 9.2))
            hands.line(to: NSPoint(x: 11.4, y: 9.2))
            hands.stroke()

            // Subtle base stand beneath the frame.
            let base = NSBezierPath()
            base.lineWidth = 1.4
            base.lineCapStyle = .round
            base.move(to: NSPoint(x: 6.2, y: 1.6))
            base.line(to: NSPoint(x: 11.8, y: 1.6))
            base.stroke()

            // Bottom-right state badge with clean cutout so the state stays legible in light & dark mode.
            switch badge {
            case .idle:
                break

            case .running:
                clearBadgeHole(center: NSPoint(x: 14.4, y: 4.1), radius: 3.2)
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: 12.0, y: 1.7, width: 4.8, height: 4.8)).fill()

            case .paused:
                clearBadgeHole(center: NSPoint(x: 14.2, y: 4.2), radius: 3.6)
                NSColor.black.setFill()
                NSBezierPath(roundedRect: NSRect(x: 12.0, y: 1.8, width: 1.6, height: 4.8), xRadius: 0.6, yRadius: 0.6).fill()
                NSBezierPath(roundedRect: NSRect(x: 14.6, y: 1.8, width: 1.6, height: 4.8), xRadius: 0.6, yRadius: 0.6).fill()

            case .attention:
                clearBadgeHole(center: NSPoint(x: 14.2, y: 4.3), radius: 3.8)
                NSColor.black.setFill()
                NSBezierPath(roundedRect: NSRect(x: 13.4, y: 3.9, width: 1.6, height: 3.5), xRadius: 0.7, yRadius: 0.7).fill()
                NSBezierPath(ovalIn: NSRect(x: 13.4, y: 1.6, width: 1.6, height: 1.6)).fill()
            }

            return true
        }
        img.isTemplate = true
        return img
    }

    private static func clearBadgeHole(center: NSPoint, radius: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .clear
        NSColor.clear.setFill()
        NSBezierPath(
            ovalIn: NSRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )
        ).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}
