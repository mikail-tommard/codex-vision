import AppKit

enum Paint {
    static let ink = NSColor(srgbRed: 0.045, green: 0.10, blue: 0.19, alpha: 1)
    static let blue = NSColor(srgbRed: 0.05, green: 0.40, blue: 0.98, alpha: 1)
    static func color(_ name: String?) -> NSColor {
        switch name {
        case "mint": return NSColor(srgbRed: 0, green: 0.66, blue: 0.52, alpha: 1)
        case "orange": return NSColor(srgbRed: 1, green: 0.40, blue: 0.07, alpha: 1)
        case "pink": return NSColor(srgbRed: 0.99, green: 0.17, blue: 0.49, alpha: 1)
        default: return blue
        }
    }
}

class FloatingPanel: NSPanel {
    init(size: NSSize, passive: Bool = false) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = !passive
        ignoresMouseEvents = passive
        sharingType = .none
        animationBehavior = .none
        appearance = NSAppearance(named: .aqua)
    }

    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { !ignoresMouseEvents }
}

// Top-left Quartz desktop points -> top-left points of a particular display.
// The primary display defines zero even when another monitor is above or left.
func displayOrigin(_ screen: NSRect, primaryTop: CGFloat) -> NSPoint {
    NSPoint(x: screen.minX, y: primaryTop - screen.maxY)
}

final class HintsView: NSView {
    var hints = [Hint]()
    var origin = NSPoint.zero
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        for hint in hints {
            let color = Paint.color(hint.color)
            let anchor = NSPoint(x: hint.x - origin.x, y: hint.y - origin.y)
            var rect = NSRect(origin: anchor, size: NSSize(width: hint.width ?? 0, height: hint.height ?? 0))
            let path: NSBezierPath
            switch hint.kind {
            case "stroke", "arrow":
                path = NSBezierPath()
                path.move(to: anchor)
                var tip = anchor, previous = anchor
                for point in hint.vertices.dropFirst() {
                    let next = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
                    guard next != tip else { continue }
                    previous = tip
                    tip = next
                    path.line(to: tip)
                }
                if hint.kind == "arrow", previous != tip {
                    let angle = atan2(tip.y - previous.y, tip.x - previous.x)
                    for offset: CGFloat in [-0.52, 0.52] {
                        path.move(to: tip)
                        path.line(to: NSPoint(x: tip.x - 13 * cos(angle + offset),
                                              y: tip.y - 13 * sin(angle + offset)))
                    }
                }
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                NSColor.white.withAlphaComponent(0.94).setStroke()
                path.lineWidth = 6
                path.stroke()
                color.setStroke()
                path.lineWidth = 3.5
                path.stroke()
                rect = path.bounds
            case "ring", "box":
                guard rect.intersects(bounds) else { continue }
                rect = rect.insetBy(dx: -4, dy: -4)
                path = hint.kind == "ring" ? NSBezierPath(ovalIn: rect) : NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9)
                color.withAlphaComponent(0.09).setFill()
                path.fill()
                NSColor.white.withAlphaComponent(0.94).setStroke()
                path.lineWidth = 6
                path.stroke()
                color.setStroke()
                path.lineWidth = 3.5
                path.stroke()
            case "pointer":
                guard bounds.contains(anchor) else { continue }
                path = NSBezierPath()
                path.move(to: anchor)
                path.curve(to: NSPoint(x: anchor.x + 23, y: anchor.y + 11),
                           controlPoint1: NSPoint(x: anchor.x + 2, y: anchor.y - 2),
                           controlPoint2: NSPoint(x: anchor.x + 18, y: anchor.y + 7))
                path.curve(to: NSPoint(x: anchor.x + 14, y: anchor.y + 17),
                           controlPoint1: NSPoint(x: anchor.x + 30, y: anchor.y + 16),
                           controlPoint2: NSPoint(x: anchor.x + 18, y: anchor.y + 15))
                path.curve(to: NSPoint(x: anchor.x + 7, y: anchor.y + 22),
                           controlPoint1: NSPoint(x: anchor.x + 12, y: anchor.y + 18),
                           controlPoint2: NSPoint(x: anchor.x + 11, y: anchor.y + 29))
                path.close()
                path.lineJoinStyle = .round
                path.lineWidth = 4
                NSColor.white.setStroke()
                path.stroke()
                color.setFill()
                path.fill()
                rect = path.bounds
            default:
                guard bounds.contains(anchor) else { continue }
                color.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: -4, dy: -4)).fill()
            }
            guard let label = hint.label, !label.isEmpty else { continue }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let text = label.components(separatedBy: .newlines).joined(separator: " ") as NSString
            let size = text.boundingRect(with: NSSize(width: min(280, bounds.width - 44), height: 100),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes).size
            let width = ceil(size.width) + 24, height = ceil(size.height) + 15
            let x = min(max(8, rect.midX - width / 2), bounds.width - width - 8)
            let y = rect.maxY + height + 18 < bounds.height ? rect.maxY + 9 : max(8, rect.minY - height - 9)
            let labelRect = NSRect(x: x, y: y, width: width, height: height)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.20)
            shadow.shadowBlurRadius = 9
            shadow.set()
            Paint.ink.withAlphaComponent(0.96).setFill()
            NSBezierPath(roundedRect: labelRect, xRadius: 11, yRadius: 11).fill()
            NSGraphicsContext.restoreGraphicsState()
            text.draw(with: labelRect.insetBy(dx: 12, dy: 7), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes)
        }
    }
}

final class Overlay {
    private var panels = [FloatingPanel]()
    private var expiry: Timer?
    private var animation: Timer?
    private var cursor: FloatingPanel?

    func show(_ hints: [Hint]) {
        clear()
        guard !hints.isEmpty, let main = NSScreen.screens.first else { return }
        for screen in NSScreen.screens {
            let origin = displayOrigin(screen.frame, primaryTop: main.frame.maxY)
            let frame = NSRect(origin: origin, size: screen.frame.size)
            guard hints.contains(where: {
                frame.intersects($0.extent.insetBy(dx: -16, dy: -16))
            }) else { continue }
            let window = FloatingPanel(size: screen.frame.size, passive: true)
            window.level = .floating
            window.setFrame(screen.frame, display: false)
            let view = HintsView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.hints = hints
            view.origin = origin
            window.contentView = view
            window.orderFrontRegardless()
            panels.append(window)
        }
        expiry = Timer.scheduledTimer(withTimeInterval: 14, repeats: false) { [weak self] _ in self?.clear() }
    }

    func clear() {
        expiry?.invalidate()
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
    }

    func follow(_ enabled: Bool) {
        animation?.invalidate()
        cursor?.orderOut(nil)
        cursor = nil
        guard enabled else { return }
        let size = NSSize(width: 34, height: 34)
        let window = FloatingPanel(size: size, passive: true)
        window.level = .floating
        let circle = NSView(frame: NSRect(origin: .zero, size: size))
        circle.wantsLayer = true
        circle.layer?.cornerRadius = 17
        circle.layer?.borderWidth = 2
        circle.layer?.borderColor = Paint.blue.withAlphaComponent(0.86).cgColor
        circle.layer?.backgroundColor = Paint.blue.withAlphaComponent(0.14).cgColor
        window.contentView = circle
        cursor = window
        let update: (Timer) -> Void = { [weak window] _ in
            let p = NSEvent.mouseLocation
            window?.setFrameOrigin(NSPoint(x: p.x - 17, y: p.y - 17))
        }
        animation = Timer.scheduledTimer(withTimeInterval: 1 / 30.0, repeats: true, block: update)
        animation?.fire()
        window.orderFrontRegardless()
    }
}
