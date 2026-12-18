import AppKit

enum Paint {
    static let ink = NSColor(srgbRed: 0.045, green: 0.10, blue: 0.19, alpha: 1)
    static let blue = NSColor(srgbRed: 0.05, green: 0.40, blue: 0.98, alpha: 1)
    static func color(_ name: String?) -> NSColor {
        switch name {
        case "mint": return NSColor(srgbRed: 0, green: 0.66, blue: 0.52, alpha: 1)
        case "green": return NSColor(srgbRed: 0.08, green: 0.73, blue: 0.30, alpha: 1)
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
        }
        let cards = callouts
        for card in cards { card.drawLeader() }
        for card in cards { card.drawBubble() }
    }

    var visibleArea: NSRect?
    var obstacles = [NSRect]()
    var callouts: [HintCallout] {
        HintCallout.layout(hints, in: bounds, origin: origin, visible: visibleArea, avoiding: obstacles)
    }
}

extension Hint {
    // Keep an empty corner of a long diagonal from capturing hover.
    func containsPointer(_ p: NSPoint) -> Bool {
        guard extent.insetBy(dx: -14, dy: -14).contains(p) else { return false }
        guard kind == "stroke" || kind == "arrow" else { return true }
        let line = vertices
        for (a, b) in zip(line, line.dropFirst()) {
            let dx = b.x - a.x, dy = b.y - a.y
            let length = dx * dx + dy * dy
            let projected = (p.x - a.x) * dx + (p.y - a.y) * dy
            let t = length == 0 ? 0 : min(1, max(0, projected / length))
            if hypot(p.x - a.x - t * dx, p.y - a.y - t * dy) <= 14 { return true }
        }
        return false
    }

    func closeFrame(in screen: NSRect, top: CGFloat) -> NSRect {
        let bounds = extent
        let x = min(max(screen.minX + 2, bounds.minX - 18), screen.maxX - 24)
        let y = min(max(screen.minY + 2, top - bounds.minY - 4), screen.maxY - 24)
        return NSRect(x: x, y: y, width: 22, height: 22)
    }
}

private final class CloseHintPanel: FloatingPanel {
    override var canBecomeKey: Bool { false }
}

// The system cursor stays visible. A small, offset pointer identifies the
// helper during actions without blocking the actual click target.
final class ActionPointer: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let halo = NSBezierPath(ovalIn: NSRect(x: 2, y: 2, width: 30, height: 30))
        Paint.blue.withAlphaComponent(0.13).setFill()
        halo.fill()
        Paint.blue.withAlphaComponent(0.86).setStroke()
        halo.lineWidth = 2
        halo.stroke()
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: 24, y: 24))
        for point in [NSPoint(x: 44, y: 31), NSPoint(x: 35, y: 35), NSPoint(x: 31, y: 44)] {
            arrow.line(to: point)
        }
        arrow.close()
        arrow.lineJoinStyle = .round
        arrow.lineWidth = 4
        NSColor.white.setStroke()
        arrow.stroke()
        Paint.blue.setFill()
        arrow.fill()
    }
}

final class Overlay {
    private var panels = [FloatingPanel]()
    private var expiry: Timer?
    private var animation: Timer?
    private var cursor: FloatingPanel?
    private(set) var marks = [Hint]()
    private var hover: Timer?
    private var closePanel: CloseHintPanel?
    private var optionsPanel: CloseHintPanel?
    private var calloutFrames = [Int: NSRect]()
    private var previewStart: Int?
    private var menuOpen = false
    var obstacles: () -> [NSRect] = { [] }
    private var hovered: Int?
    private var corridor = NSRect.zero
    private var lastHit: TimeInterval = 0

    func show(_ hints: [Hint], dismissible: Bool = true) {
        let kept = marks.filter(\.pinned)
        clear()
        if !dismissible { previewStart = kept.count }
        marks = kept + hints.prefix(8)
        guard !marks.isEmpty else { return }
        redraw()
        if dismissible || !kept.isEmpty {
            hover = Timer.scheduledTimer(withTimeInterval: 0.075, repeats: true) { [weak self] _ in
                self?.updateHover()
            }
        }
        scheduleExpiry()
    }

    func clearTemporary() {
        if marks.contains(where: { !$0.pinned }) { show([]) }
    }

    // A reply may be laid out after the assistant has drawn its annotations.
    // Only reflow labels if an actual panel now covers one of them.
    func avoidPanels() {
        guard !menuOpen, !calloutFrames.isEmpty else { return }
        let visible = obstacles()
        if calloutFrames.values.contains(where: { card in visible.contains(where: { card.intersects($0) }) }) {
            redraw()
        }
    }

    private func scheduleExpiry() {
        expiry?.invalidate()
        guard marks.contains(where: { !$0.pinned }) else { return }
        expiry = Timer.scheduledTimer(withTimeInterval: 14, repeats: false) { [weak self] _ in
            guard let self else { return }
            if self.menuOpen || self.hovered != nil { self.scheduleExpiry() }
            else { self.clearTemporary() }
        }
    }

    private func redraw() {
        endHover()
        calloutFrames.removeAll()
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
        guard let main = NSScreen.screens.first else { return }
        for screen in NSScreen.screens {
            let origin = displayOrigin(screen.frame, primaryTop: main.frame.maxY)
            let frame = NSRect(origin: origin, size: screen.frame.size)
            guard marks.contains(where: {
                frame.intersects($0.extent.insetBy(dx: -16, dy: -16))
            }) else { continue }
            let window = FloatingPanel(size: screen.frame.size, passive: true)
            window.level = .floating
            window.setFrame(screen.frame, display: false)
            let view = HintsView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.hints = marks
            view.origin = origin
            func local(_ r: NSRect) -> NSRect {
                NSRect(x: r.minX - screen.frame.minX, y: screen.frame.maxY - r.maxY, width: r.width, height: r.height)
            }
            view.visibleArea = local(screen.visibleFrame)
            view.obstacles = obstacles().map(local)
            for card in view.callouts {
                let r = card.frame
                calloutFrames[card.index] = NSRect(x: screen.frame.minX + r.minX, y: screen.frame.maxY - r.maxY,
                                                  width: r.width, height: r.height)
            }
            window.contentView = view
            window.orderFrontRegardless()
            panels.append(window)
        }
    }

    func updateHover(at mouse: NSPoint = NSEvent.mouseLocation) {
        guard !menuOpen, cursor == nil, let main = NSScreen.screens.first, NSEvent.pressedMouseButtons == 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if [closePanel, optionsPanel].compactMap({ $0 }).contains(where: {
            $0.isVisible && $0.frame.insetBy(dx: -5, dy: -5).contains(mouse)
        }) {
            lastHit = now
            return
        }
        let point = NSPoint(x: mouse.x, y: main.frame.maxY - mouse.y)
        let limit = previewStart ?? marks.count
        let label = marks.indices.last { $0 < limit && calloutFrames[$0]?.contains(mouse) == true }
        guard let index = label ?? marks.indices.last(where: { $0 < limit && marks[$0].containsPointer(point) }),
              let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) else {
            // Give the pointer time to travel from the line to its close button.
            if !corridor.contains(mouse) || now - lastHit > 1.25 { endHover() }
            return
        }
        lastHit = now
        let area = screen.visibleFrame
        var frame = marks[index].closeFrame(in: area, top: main.frame.maxY)
        let card = calloutFrames[index]
        if let card, area.intersects(card) {
            frame.origin = NSPoint(x: min(area.maxX - 24, card.maxX - 10), y: min(area.maxY - 24, card.maxY - 8))
        }
        if hovered == index && closePanel?.frame == frame { return }
        hovered = index
        let bounds = marks[index].extent
        corridor = NSRect(x: bounds.minX, y: main.frame.maxY - bounds.maxY,
                          width: bounds.width, height: bounds.height).union(frame).insetBy(dx: -18, dy: -18)
        if let card { corridor = corridor.union(card.insetBy(dx: -8, dy: -8)) }
        if closePanel == nil {
            let window = CloseHintPanel(size: frame.size)
            window.hasShadow = false
            window.level = .floating
            let button = panelButton("xmark.circle.fill", "Убрать этот рисунок", 19)
            button.frame = NSRect(origin: .zero, size: frame.size)
            button.wantsLayer = true
            button.layer?.cornerRadius = 11
            button.layer?.backgroundColor = NSColor.white.cgColor
            button.target = self
            button.action = #selector(dismissHint)
            window.contentView = button
            closePanel = window
        }
        closePanel?.setFrame(frame, display: false)
        closePanel?.orderFrontRegardless()
        if card != nil {
            if optionsPanel == nil {
                let window = CloseHintPanel(size: frame.size)
                window.hasShadow = false
                window.level = .floating
                let button = panelButton("ellipsis.circle.fill", "Закрепить или изменить подсказку", 19)
                button.frame = NSRect(origin: .zero, size: frame.size)
                button.wantsLayer = true
                button.layer?.cornerRadius = 11
                button.layer?.backgroundColor = NSColor.white.cgColor
                button.target = self
                button.action = #selector(hintMenu(_:))
                window.contentView = button
                optionsPanel = window
            }
            optionsPanel?.setFrame(frame.offsetBy(dx: -24, dy: 0), display: false)
            optionsPanel?.orderFrontRegardless()
        } else {
            optionsPanel?.orderOut(nil)
        }
    }

    private func endHover() {
        guard hovered != nil else { return }
        closePanel?.orderOut(nil)
        optionsPanel?.orderOut(nil)
        hovered = nil
    }

    @objc private func dismissHint() {
        if let index = hovered { remove(at: index) }
    }

    func remove(at index: Int) {
        guard marks.indices.contains(index) else { return }
        endHover()
        marks.remove(at: index)
        if let start = previewStart, index < start { previewStart = start - 1 }
        if marks.isEmpty { clear() } else { redraw() }
    }

    func change(at index: Int, _ change: HintChange) {
        guard marks.indices.contains(index), index < (previewStart ?? marks.count) else { return }
        switch change {
        case .pin(let value):
            guard !value || marks[index].pinned || marks.filter(\.pinned).count < 8 else { return }
            marks[index].pinned = value
        case .color(let value): marks[index].color = value
        case .size(let value): marks[index].size = value
        case .side(let value): marks[index].side = value
        }
        redraw()
        scheduleExpiry()
    }

    @objc private func hintMenu(_ sender: NSButton) {
        guard let index = hovered, marks.indices.contains(index) else { return }
        let hint = marks[index]
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ parent: NSMenu, _ name: String, _ change: HintChange, selected: Bool = false) -> NSMenuItem {
            let item = parent.addItem(withTitle: name, action: #selector(editHint(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = change
            item.state = selected ? .on : .off
            return item
        }
        let pin = add(menu, hint.pinned ? "Открепить" : "Закрепить", .pin(!hint.pinned))
        pin.isEnabled = hint.pinned || marks.filter(\.pinned).count < 8
        menu.addItem(.separator())
        func choices(_ title: String, _ options: [(String, String)], current: String, change: (String) -> HintChange) {
            let sub = NSMenu()
            let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            item.submenu = sub
            for (name, value) in options {
                _ = add(sub, name, change(value), selected: current == value)
            }
        }
        choices("Цвет", [("Синий","blue"), ("Мятный","mint"), ("Зелёный","green"),
                         ("Оранжевый","orange"), ("Розовый","pink")], current: hint.color ?? "blue", change: HintChange.color)
        choices("Размер", [("Мелкий","small"), ("Обычный","normal"), ("Крупный","large")],
                current: hint.size ?? "normal", change: HintChange.size)
        choices("Расположение", [("Автоматически","auto"), ("Слева","left"), ("Справа","right"),
                                 ("Сверху","above"), ("Снизу","below")], current: hint.side ?? "auto", change: HintChange.side)
        menuOpen = true
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -3), in: sender)
        menuOpen = false
    }

    @objc private func editHint(_ sender: NSMenuItem) {
        if let index = hovered, let edit = sender.representedObject as? HintChange { change(at: index, edit) }
    }

    func clear() {
        expiry?.invalidate()
        hover?.invalidate()
        endHover()
        closePanel = nil
        optionsPanel = nil
        calloutFrames.removeAll()
        previewStart = nil
        marks.removeAll()
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
    }

    func follow(_ enabled: Bool) {
        animation?.invalidate()
        cursor?.orderOut(nil)
        cursor = nil
        guard enabled else { return }
        endHover()
        let size = NSSize(width: 48, height: 48)
        let window = FloatingPanel(size: size, passive: true)
        window.level = .floating
        window.contentView = ActionPointer(frame: NSRect(origin: .zero, size: size))
        cursor = window
        let update: (Timer) -> Void = { [weak window] _ in
            let p = NSEvent.mouseLocation
            let origin = NSPoint(x: p.x - 17, y: p.y - 31)
            if window?.frame.origin != origin { window?.setFrameOrigin(origin) }
        }
        animation = Timer.scheduledTimer(withTimeInterval: 1 / 60.0, repeats: true, block: update)
        animation?.fire()
        window.orderFrontRegardless()
    }
}
