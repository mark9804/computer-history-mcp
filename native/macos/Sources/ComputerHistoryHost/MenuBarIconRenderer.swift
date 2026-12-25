import AppKit
import HostCore

@MainActor
enum MenuBarIconRenderer {
    static func image(for badge: HostBadgeState, hasUpdate: Bool = false) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: true) { _ in
            let primaryAlpha: CGFloat = (badge == .idle) ? 0.52 : 1.0
            let fg = NSColor.black.withAlphaComponent(primaryAlpha)
            fg.setStroke()
            fg.setFill()

            // Widescreen desktop monitor bezel (1.47:1 aspect ratio).
            let screenRect = NSRect(x: 1.5, y: 2.2, width: 15.0, height: 10.2)
            let screenPath = NSBezierPath(roundedRect: screenRect, xRadius: 2.0, yRadius: 2.0)
            screenPath.lineWidth = 1.5
            screenPath.stroke()

            // Connected T-stand neck and base foot beneath the monitor.
            let stand = NSBezierPath()
            stand.lineWidth = 1.5
            stand.lineCapStyle = .round
            stand.move(to: NSPoint(x: 9.0, y: 12.4))
            stand.line(to: NSPoint(x: 9.0, y: 15.4))
            stand.move(to: NSPoint(x: 5.4, y: 15.4))
            stand.line(to: NSPoint(x: 12.6, y: 15.4))
            stand.stroke()

            // In-screen state glyph keeps the outer monitor silhouette intact across all states.
            switch badge {
            case .idle:
                break

            case .running:
                let lines = NSBezierPath()
                lines.lineWidth = 1.45
                lines.lineCapStyle = .round
                lines.move(to: NSPoint(x: 4.3, y: 5.8))
                lines.line(to: NSPoint(x: 13.5, y: 5.8))
                lines.move(to: NSPoint(x: 4.3, y: 8.8))
                lines.line(to: NSPoint(x: 10.2, y: 8.8))
                lines.stroke()

            case .paused:
                NSBezierPath(roundedRect: NSRect(x: 6.6, y: 4.9, width: 1.65, height: 4.8), xRadius: 0.7, yRadius: 0.7).fill()
                NSBezierPath(roundedRect: NSRect(x: 9.75, y: 4.9, width: 1.65, height: 4.8), xRadius: 0.7, yRadius: 0.7).fill()

            case .attention:
                NSBezierPath(roundedRect: NSRect(x: 8.15, y: 4.3, width: 1.7, height: 3.6), xRadius: 0.85, yRadius: 0.85).fill()
                NSBezierPath(ovalIn: NSRect(x: 8.1, y: 8.7, width: 1.8, height: 1.8)).fill()
            }

            if hasUpdate {
                // Carve a knockout ring before filling the bottom-right dot so the update badge
                // stays crisp against the monitor corner while preserving macOS template vibrancy.
                if let cgContext = NSGraphicsContext.current?.cgContext {
                    cgContext.saveGState()
                    cgContext.setBlendMode(.clear)
                    NSBezierPath(ovalIn: NSRect(x: 12.55, y: 12.15, width: 5.7, height: 5.7)).fill()
                    cgContext.restoreGState()
                }
                NSColor.black.withAlphaComponent(1.0).setFill()
                NSBezierPath(ovalIn: NSRect(x: 13.5, y: 13.1, width: 3.8, height: 3.8)).fill()
            }

            return true
        }
        img.isTemplate = true
        return img
    }
}
