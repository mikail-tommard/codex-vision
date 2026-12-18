import AppKit

// Only this display path consumes OCR output. Nothing here enters the
// command parser, model conversation, transcript, or saved notes.
struct VideoLine: Decodable, Equatable {
    struct Bounds: Decodable, Equatable {
        let x, y, width, height: Int
    }
    let bounds: Bounds
    let text: String

    func rect(top: CGFloat) -> NSRect {
        NSRect(x: CGFloat(bounds.x), y: top - CGFloat(bounds.y) - CGFloat(bounds.height),
               width: CGFloat(bounds.width), height: CGFloat(bounds.height))
    }
}

struct VideoLabelState {
    private(set) var lines = [VideoLine]()
    private var cache = [String: String]()
    private var order = [String]()

    mutating func replace(_ input: [VideoLine]) -> [String] {
        lines = Array(input.prefix(10))
        var missing = [String]()
        for line in lines where cache[line.text] == nil && !missing.contains(line.text) {
            missing.append(line.text)
        }
        return missing
    }

    mutating func accept(_ original: String, _ translation: String) -> Bool {
        guard lines.contains(where: { $0.text == original }) else { return false }
        if cache[original] == nil {
            if order.count >= 80 { cache.removeValue(forKey: order.removeFirst()) }
            order.append(original)
        }
        cache[original] = translation
        return true
    }

    func translation(for line: VideoLine) -> String? {
        guard let value = cache[line.text], !value.isEmpty,
              value.caseInsensitiveCompare(line.text) != .orderedSame else { return nil }
        return value
    }

    // Keep the original visible. Prefer a nearby free space to covering
    // another word, a subtitle, or part of the panel.
    static func place(_ size: NSSize, beside source: NSRect, in screen: NSRect, avoiding busy: [NSRect]) -> NSRect? {
        let room = screen.insetBy(dx: 6, dy: 6)
        guard size.width <= room.width, size.height <= room.height else { return nil }
        let x = min(room.maxX - size.width, max(room.minX, source.midX - size.width / 2))
        let y = min(room.maxY - size.height, max(room.minY, source.midY - size.height / 2))
        let points = [
            NSPoint(x: source.maxX + 8, y: y), NSPoint(x: x, y: source.minY - 5 - size.height),
            NSPoint(x: x, y: source.maxY + 5), NSPoint(x: source.minX - size.width - 8, y: y)
        ]
        for point in points {
            let frame = NSRect(origin: NSPoint(x: point.x.rounded(), y: point.y.rounded()), size: size)
            if room.contains(frame), !frame.intersects(source),
               !busy.contains(where: { $0.intersects(frame.insetBy(dx: -3, dy: -3)) }) { return frame }
        }
        return nil
    }
}

final class VideoBadge: FloatingPanel {
    private let words = NSTextField(labelWithString: "")
    private let font = NSFont.systemFont(ofSize: 15, weight: .semibold)
    init() {
        super.init(size: NSSize(width: 100, height: 32), passive: true)
        title = "Перевод надписи"
        level = .floating
        let surface = contentView!
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 9
        surface.layer?.cornerCurve = .continuous
        surface.layer?.masksToBounds = true
        surface.layer?.backgroundColor = NSColor(srgbRed: 0.035, green: 0.075, blue: 0.10, alpha: 0.93).cgColor
        surface.layer?.borderColor = NSColor(srgbRed: 0.47, green: 0.94, blue: 0.86, alpha: 0.6).cgColor
        surface.layer?.borderWidth = 1
        words.font = font
        words.textColor = NSColor(srgbRed: 0.81, green: 1, blue: 0.95, alpha: 1)
        words.maximumNumberOfLines = 4
        words.cell?.wraps = true
        words.cell?.isScrollable = false
        words.lineBreakMode = .byWordWrapping
        surface.addSubview(words)
    }

    func measure(_ text: String, limit: CGFloat) -> NSSize {
        let width = min(395, max(110, limit - 24))
        let size = (text as NSString).boundingRect(with: NSSize(width: width, height: 1000),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).size
        return NSSize(width: min(width, ceil(size.width)) + 24, height: min(80, ceil(size.height)) + 12)
    }

    func present(_ text: String, at rect: NSRect) {
        if frame != rect { setFrame(rect, display: false) }
        words.frame = NSRect(origin: .zero, size: rect.size).insetBy(dx: 9, dy: 5)
        if words.stringValue != text { words.stringValue = text }
        if !isVisible { orderFrontRegardless() }
    }
}

// Main-thread coordination. Never queue multiple scans or let an old
// response attach to a new scene, selection, application or LIVE session.
final class VideoLabels {
    private var state = VideoLabelState()
    private var badges = [VideoBadge]()
    private var timer: Timer?
    private var owner: NSRunningApplication?
    private var locator: VideoLocator?
    private let queue = DispatchQueue(label: "vision.video.labels", qos: .utility)
    private var locating = false
    private var selected: NSRect?
    private var cursor = NSPoint.zero
    private var region: NSRect?
    private var counter: UInt64 = 0
    private var revision: UInt64 = 0
    private var pending: UInt64?
    private var sentAt: TimeInterval = 0
    private var warned = false
    private var failures = 0
    private let frontmost: () -> NSRunningApplication?
    var onScan: (NSRect, UInt64, UInt64) -> Bool = { _, _, _ in false }
    var onNeeded: ([String]) -> Void = { _ in }
    var onMissing: () -> Void = {}
    var onUnavailable: () -> Void = {}
    var onCancel: () -> Void = {}
    var obstacles: () -> [NSRect] = { [] }
    var running: Bool { timer != nil }

    init(frontmost: @escaping () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }) {
        self.frontmost = frontmost
    }

    func start(fixed: NSRect?, application: NSRunningApplication?, cursor: NSPoint = NSEvent.mouseLocation) {
        guard !running else { return }
        owner = application
        selected = fixed
        self.cursor = cursor
        if selected == nil { locator = VideoLocator(application: owner) }
        timer = Timer.scheduledTimer(withTimeInterval: 0.48, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    private var foreground: Bool {
        guard let owner, !owner.isTerminated else { return false }
        return owner.processIdentifier == frontmost()?.processIdentifier
    }

    func focusChanged() {
        if running && !foreground { clear() }
    }

    private func tick() {
        guard running, !locating, let top = NSScreen.screens.first?.frame.maxY else { return }
        guard foreground else {
            clear()
            if owner == nil && !warned { warned = true; onMissing() }
            return
        }
        if let selected { scan(selected); return }
        guard let locator else { scan(nil); return }
        let point = CGPoint(x: cursor.x, y: top - cursor.y)
        locating = true
        queue.async { [weak self] in
            let player = locator.locate(cursor: point, primaryTop: top, requirePlayer: true)
            DispatchQueue.main.async {
                guard let self, self.locator === locator else { return }
                self.locating = false
                if self.foreground { self.scan(player) } else { self.clear() }
            }
        }
    }

    private func scan(_ box: NSRect?) {
        // Only recognize pixels fully inside one display and the player.
        var best: NSRect?
        if let box {
            for screen in NSScreen.screens {
                let part = screen.frame.intersection(box)
                guard !part.isNull, part.width >= 160, part.height >= 90 else { continue }
                if let best, best.width * best.height >= part.width * part.height { continue }
                best = part.integralInward
            }
        }
        guard let crop = best else {
            clear()
            if !warned { warned = true; onMissing() }
            return
        }
        warned = false
        if crop != region { clear(); region = crop }
        let now = ProcessInfo.processInfo.systemUptime
        if pending != nil && now - sentAt < 3.5 { return }
        counter &+= 1
        if onScan(crop, counter, revision) {
            pending = counter
            sentAt = now
        } else { clear() }
    }

    func receive(id: UInt64, revision: UInt64, lines: [VideoLine]?) {
        guard running, pending == id, let region else { return }
        pending = nil
        guard foreground, let top = NSScreen.screens.first?.frame.maxY else { clear(); return }
        guard revision > 0 else {
            clear()
            failures += 1
            if failures == 3 { onUnavailable() }
            return
        }
        failures = 0
        if self.revision != revision {
            self.revision = revision
            let current = (lines ?? []).filter { region.contains($0.rect(top: top)) }
            if current != state.lines {
                let needed = state.replace(current)
                onNeeded(needed)
            }
        }
        draw()
    }

    func accept(_ original: String, _ translation: String) {
        if running && foreground && state.accept(original, translation) { draw() }
    }

    private func draw() {
        guard let top = NSScreen.screens.first?.frame.maxY, let region,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(region) }) else { clear(); return }
        var busy = obstacles() + state.lines.map { $0.rect(top: top) }
        var shown = 0
        for line in state.lines {
            guard let text = state.translation(for: line) else { continue }
            if badges.count == shown { badges.append(VideoBadge()) }
            let badge = badges[shown]
            let size = badge.measure(text, limit: min(screen.visibleFrame.width, max(225, region.width * 0.5)))
            guard let rect = VideoLabelState.place(size, beside: line.rect(top: top),
                                                  in: screen.visibleFrame, avoiding: busy) else { continue }
            badge.present(text, at: rect)
            busy.append(rect)
            shown += 1
        }
        for badge in badges.dropFirst(shown) where badge.isVisible { badge.orderOut(nil) }
    }

    private func clear() {
        if pending != nil { onCancel() }
        pending = nil
        region = nil
        revision = 0
        if !state.lines.isEmpty { _ = state.replace([]); onNeeded([]) }
        for badge in badges where badge.isVisible { badge.orderOut(nil) }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        clear()
        state = VideoLabelState()
        locator = nil
        selected = nil
        locating = false
        owner = nil
        warned = false
        failures = 0
    }
}

private extension NSRect {
    var integralInward: NSRect {
        NSRect(x: ceil(minX), y: ceil(minY), width: floor(maxX) - ceil(minX), height: floor(maxY) - ceil(minY))
    }
}

// A manual crop is available even for a canvas player without a video AX
// element. The selector draws over the screen without taking a screenshot.
final class VideoPicker {
    private var panels = [FloatingPanel]()
    var onFinish: (NSRect?) -> Void = { _ in }
    var active: Bool { !panels.isEmpty }

    func show() {
        guard !active else { return }
        for screen in NSScreen.screens {
            let panel = FloatingPanel(size: screen.frame.size)
            panel.level = .screenSaver
            panel.hasShadow = false
            panel.becomesKeyOnlyIfNeeded = false
            panel.setFrame(screen.frame, display: false)
            let selection = Selection(frame: NSRect(origin: .zero, size: screen.frame.size))
            selection.finish = { [weak self] rect in self?.finish(rect) }
            panel.contentView = selection
            panels.append(panel)
            panel.orderFrontRegardless()
            if screen.frame.contains(NSEvent.mouseLocation) {
                panel.makeKey()
                panel.makeFirstResponder(selection)
            }
        }
    }

    func finish(_ crop: NSRect? = nil) {
        guard active else { return }
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
        onFinish(crop)
    }

    private final class Selection: NSView {
        var finish: (NSRect?) -> Void = { _ in }
        private var start: NSPoint?
        private var drag = NSRect.zero
        private var hint = "Обведите видео мышью  ·  Esc для отмены"
        override var acceptsFirstResponder: Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
        override func cancelOperation(_ sender: Any?) { finish(nil) }
        override func rightMouseDown(with event: NSEvent) { finish(nil) }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { finish(nil) }
        }
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            start = event.locationInWindow
            drag = .zero
            needsDisplay = true
        }
        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            let point = event.locationInWindow
            drag = NSRect(x: min(start.x, point.x), y: min(start.y, point.y),
                          width: abs(point.x - start.x), height: abs(point.y - start.y)).intersection(bounds)
            needsDisplay = true
        }
        override func mouseUp(with event: NSEvent) {
            guard start != nil, let window else { return }
            mouseDragged(with: event)
            start = nil
            let area = window.convertToScreen(drag).integralInward
            if area.width >= 160 && area.height >= 90 { finish(area); return }
            hint = "Выделите область от 160 × 90  ·  Esc для отмены"
            drag = .zero
            needsDisplay = true
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.black.withAlphaComponent(0.38).setFill()
            bounds.fill(using: .copy)
            if !drag.isEmpty {
                NSColor.clear.setFill()
                drag.fill(using: .copy)
                NSColor.systemMint.setStroke()
                let edge = NSBezierPath(rect: drag)
                edge.lineWidth = 2
                edge.stroke()
            }
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 16, weight: .medium),
                                                       .foregroundColor: NSColor.white]
            let size = (hint as NSString).size(withAttributes: attrs)
            let origin = NSPoint(x: (bounds.width - size.width) / 2, y: bounds.maxY - 72)
            NSColor.black.withAlphaComponent(0.8).setFill()
            NSBezierPath(roundedRect: NSRect(origin: origin, size: size).insetBy(dx: -18, dy: -10),
                         xRadius: 16, yRadius: 16).fill()
            (hint as NSString).draw(at: origin, withAttributes: attrs)
        }
    }
}
