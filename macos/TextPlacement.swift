import AppKit
import ApplicationServices

// Screen coordinates here are in AppKit points, including monitors with
// negative origins. Use the actual player when the app exposes it to AX.
struct SubtitleAnchor {
    var position: CaptionPosition
    var screen: NSRect
    var pointer: NSPoint
    var player: NSRect?
    var manual: NSPoint?
    var offset = NSPoint.zero

    // Choose a side with enough room for at least a short two-line caption.
    // Use the same side for measurement and layout so the strip never jumps
    // between sides as its text changes.
    private var side: (right: Bool, width: CGFloat)? {
        guard let player, [.nearVideo, .leftVideo, .rightVideo].contains(position) else { return nil }
        let left = player.minX - screen.minX - 28, right = screen.maxX - player.maxX - 28
        let useRight = position == .rightVideo || (position == .nearVideo && right >= left)
        let space = useRight ? right : left
        return space >= 250 ? (useRight, min(space, 530)) : nil
    }

    var width: CGFloat {
        if let side { return floor(side.width) }
        let available = (position.followsPlayer ? player?.width : nil) ?? screen.width
        let ratio: CGFloat = position.followsPlayer ? 0.88 : 0.60
        return floor(min(840, max(220, available * ratio), screen.width - 32))
    }

    func frame(for size: NSSize, avoiding panel: NSRect) -> NSRect {
        let bounds = screen.insetBy(dx: 16, dy: 16)
        let w = min(size.width, bounds.width), h = size.height
        var x = bounds.midX - w / 2, y = bounds.midY - h / 2
        switch position {
        case .topLeft, .left, .bottomLeft: x = bounds.minX
        case .topRight, .right, .bottomRight: x = bounds.maxX - w
        default: break
        }
        switch position {
        case .topLeft, .topRight, .top: y = bounds.maxY - h
        case .bottomLeft, .bottomRight, .bottom: y = bounds.minY
        case .cursor: x = pointer.x - w / 2; y = pointer.y - h / 2
        case .video, .overVideo, .nearVideo, .leftVideo, .rightVideo, .aboveVideo:
            let video = player ?? screen
            x = video.midX - w / 2
            // Place below the content if there is space. In full screen,
            // sit inside the bottom edge above the playback controls.
            let outside = video.minY - 8 - h
            let inset = min(72, max(28, video.height * 0.08))
            y = video.minY + min(inset, max(0, video.height - h))
            if let side {
                x = side.right ? video.maxX + 12 : video.minX - 12 - w
                y = video.midY - h / 2
            } else if position == .aboveVideo {
                y = video.maxY + 8 + h <= bounds.maxY ? video.maxY + 8 : video.maxY - h - 16
            } else if [.video, .nearVideo].contains(position), outside >= bounds.minY {
                y = outside
            } else if position == .leftVideo {
                x = video.minX + 12
            } else if position == .rightVideo {
                x = video.maxX - w - 12
            }
        default: break
        }
        if let point = manual { x = point.x - w / 2; y = point.y }
        x += offset.x
        y += offset.y
        x = max(bounds.minX, min(bounds.maxX - w, x))
        y = max(bounds.minY, min(bounds.maxY - h, y))
        if manual == nil && position != .cursor && offset == .zero &&
            NSRect(x: x, y: y, width: w, height: h).intersects(panel.insetBy(dx: -8, dy: -8)) {
            y = max(bounds.minY, panel.minY - 10 - h)
        }
        return NSRect(x: x.rounded(), y: y.rounded(), width: w, height: h)
    }
}

// Read only geometry, roles and well-known HTML player identifiers. Never
// inspect web page text, send input, switch applications, or activate windows.
final class VideoLocator {
    private let app: AXUIElement
    private var window: AXUIElement?
    private var player: AXUIElement?
    private var lastSearch: TimeInterval = -10
    private var started = false

    init?(application: NSRunningApplication? = NSWorkspace.shared.frontmostApplication) {
        guard AXIsProcessTrusted(), let process = application,
              process.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        app = AXUIElementCreateApplication(process.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.08)
    }

    private func attribute(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, key as CFString, &result) == .success else { return nil }
        return result
    }

    private func element(_ item: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(item, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func bounds(_ item: AXUIElement) -> NSRect? {
        guard let p = attribute(item, "AXPosition"), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = attribute(item, "AXSize"), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size),
              size.width >= 160, size.height >= 90, point.x.isFinite, point.y.isFinite,
              size.width.isFinite, size.height.isFinite else { return nil }
        return NSRect(origin: point, size: size)
    }

    private func isVideo(_ node: AXUIElement, role: String) -> Bool {
        if ["AXVideo", "AXMediaPlayer", "AXVideoPlayer"].contains(role) { return true }
        guard ["AXGroup", "AXUnknown", "AXImage"].contains(role) else { return false }
        let subrole = attribute(node, "AXSubrole") as? String ?? ""
        if ["AXVideo", "AXVideoPlayer", "AXMediaPlayer"].contains(subrole) { return true }
        let kind = (attribute(node, "AXRoleDescription") as? String)?.lowercased() ?? ""
        if ["видео", "видеопроигрыватель", "video", "video player"].contains(kind) { return true }
        let id = attribute(node, "AXDOMIdentifier") as? String ?? ""
        if ["movie_player", "video-player", "player-container", "html5-video-player"].contains(id) { return true }
        let classes = attribute(node, "AXDOMClassList") as? [String] ?? []
        return classes.contains { ["html5-main-video", "html5-video-player", "video-js"].contains($0) }
    }

    private func lookup(in root: AXUIElement, cursor: CGPoint) -> AXUIElement? {
        // Check the pointed-at element and its ancestors first. A bounded
        // traversal also works when the user has moved back to the panel.
        var pointed: AXUIElement?
        AXUIElementCopyElementAtPosition(app, Float(cursor.x), Float(cursor.y), &pointed)
        for _ in 0..<12 {
            guard let item = pointed else { break }
            let role = attribute(item, "AXRole") as? String ?? ""
            if isVideo(item, role: role), bounds(item) != nil { return item }
            if role == "AXWindow" { break }
            pointed = element(item, "AXParent")
        }
        let end = ProcessInfo.processInfo.systemUptime + 0.18
        var nodes = [root]
        var best: AXUIElement?, area: CGFloat = 0
        for _ in 0..<140 {
            guard let item = nodes.popLast(), ProcessInfo.processInfo.systemUptime < end else { break }
            let role = attribute(item, "AXRole") as? String ?? ""
            if isVideo(item, role: role), let rect = bounds(item), rect.width * rect.height > area {
                best = item
                area = rect.width * rect.height
            }
            guard ["AXWindow", "AXGroup", "AXSplitGroup", "AXScrollArea", "AXWebArea",
                   "AXLayoutArea", "AXUnknown", "AXTabGroup"].contains(role), nodes.count < 148 else { continue }
            var array: CFArray?
            if AXUIElementCopyAttributeValues(item, "AXChildren" as CFString, 0, 40, &array) == .success,
               let children = array as? [AXUIElement] {
                nodes.append(contentsOf: children.reversed())
            }
        }
        return best
    }

    // Only called on a dedicated serial queue. Don't follow another app
    // just because the user looks away from the player for a moment.
    func locate(cursor: CGPoint, primaryTop: CGFloat, requirePlayer: Bool = false) -> NSRect? {
        if !started {
            window = element(app, "AXFocusedWindow") ?? element(app, "AXMainWindow") ??
                (attribute(app, "AXWindows") as? [AXUIElement])?.first
            started = window != nil
        }
        guard let window = window, let frame = bounds(window) else { return nil }
        if requirePlayer, let focused = element(app, "AXFocusedWindow"), !CFEqual(window, focused) { return nil }
        if let node = player, bounds(node) == nil { player = nil }
        let now = ProcessInfo.processInfo.systemUptime
        if player == nil && now - lastSearch > 4 {
            player = lookup(in: window, cursor: cursor)
            lastSearch = now
        }
        var visiblePlayer: NSRect?
        if let node = player, let rect = bounds(node) {
            if requirePlayer {
                if let containing = element(node, "AXWindow"), !CFEqual(window, containing) { return nil }
                if attribute(window, "AXMinimized") as? Bool == true || attribute(node, "AXHidden") as? Bool == true { return nil }
            }
            let visible = frame.intersection(rect)
            if visible.width >= 160 && visible.height >= 90 { visiblePlayer = visible }
            else { player = nil }
        }
        if requirePlayer && visiblePlayer == nil { return nil }
        let box = visiblePlayer ?? frame
        return NSRect(x: box.minX, y: primaryTop - box.maxY, width: box.width, height: box.height)
    }
}

// Reused by subtitles and normal Codex replies. A spoken "here" captures
// the pointer once, not every time another word arrives.
final class TextPlacement {
    private let locateQueue = DispatchQueue(label: "vision.video.geometry", qos: .utility)
    private var locator: VideoLocator?
    private var timer: Timer?
    private var locating = false
    private(set) var fixedVideo: NSRect?
    private(set) var anchor: SubtitleAnchor
    var onChange: () -> Void = {}

    init() {
        let origin = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 720)
        anchor = SubtitleAnchor(position: .panel, screen: origin, pointer: .zero)
    }

    var position: CaptionPosition { anchor.position }

    func choose(_ position: CaptionPosition) {
        pause()
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        anchor = SubtitleAnchor(position: position, screen: screen?.visibleFrame ?? anchor.screen, pointer: mouse)
        if position.followsPlayer {
            if let fixedVideo { pinVideo(fixedVideo); return }
            else { locator = VideoLocator() }
        }
        onChange()
    }

    func pinVideo(_ rect: NSRect?) {
        if rect == nil && fixedVideo == nil { return }
        fixedVideo = rect
        guard position.followsPlayer else { return }
        pause()
        anchor.player = rect
        if let rect, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: rect.midX, y: rect.midY)) }) {
            anchor.screen = screen.visibleFrame
        }
        onChange()
    }

    @discardableResult
    func choose(_ request: CaptionRequest, current: NSRect?) -> Bool {
        guard let target = request.target else {
            if let position = request.position { choose(position) }
            return true
        }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return false }
        let point: NSPoint
        switch target {
        case .offset(let x, let y):
            if position != .panel {
                if let current {
                    // Measure from the visible strip even if the previous
                    // movement hit a screen edge. Don't build up hidden drift.
                    anchor.offset = .zero
                    let base = anchor.frame(for: current.size, avoiding: .zero)
                    let room = anchor.screen.insetBy(dx: 16, dy: 16)
                    let left = min(room.maxX - current.width, max(room.minX, current.minX + CGFloat(x)))
                    let bottom = min(room.maxY - current.height, max(room.minY, current.minY - CGFloat(y)))
                    anchor.offset = NSPoint(x: left - base.minX, y: bottom - base.minY)
                } else {
                    anchor.offset.x += CGFloat(x)
                    anchor.offset.y -= CGFloat(y)
                }
                onChange()
                return true
            }
            let origin = current.map { NSPoint(x: $0.midX, y: $0.midY) } ?? mouse
            point = NSPoint(x: origin.x + CGFloat(x), y: origin.y - CGFloat(y))
        case .percent(let x, let y):
            let b = screen.visibleFrame
            point = NSPoint(x: min(b.maxX-1, b.minX + b.width * CGFloat(x) / 100),
                            y: min(b.maxY-1, b.maxY - b.height * CGFloat(y) / 100))
        case .screen(let x, let y):
            guard x >= 0, y >= 0, CGFloat(x) < screen.frame.width, CGFloat(y) < screen.frame.height else { return false }
            point = NSPoint(x: screen.frame.minX + CGFloat(x), y: screen.frame.maxY - CGFloat(y))
        case .desktop(let x, let y):
            guard let top = NSScreen.screens.first?.frame.maxY else { return false }
            point = NSPoint(x: CGFloat(x), y: top - CGFloat(y))
        }
        guard let display = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: point.x, y: point.y - 0.01)) }) ??
                NSScreen.screens.first(where: { $0.frame.contains(point) }) else { return false }
        pause()
        anchor = SubtitleAnchor(position: .cursor, screen: display.visibleFrame, pointer: point)
        onChange()
        return true
    }

    func move(to frame: NSRect) {
        pause()
        let point = NSPoint(x: frame.midX, y: frame.midY)
        if let display = NSScreen.screens.first(where: { $0.frame.contains(point) }) {
            anchor.screen = display.visibleFrame
        }
        anchor.manual = NSPoint(x: frame.midX, y: frame.minY)
        anchor.offset = .zero
    }

    func watch() {
        guard position.followsPlayer, fixedVideo == nil, anchor.manual == nil, timer == nil else { return }
        if locator == nil { locator = VideoLocator() }
        guard locator != nil else { return }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func tick() {
        guard let locator = locator, !locating, let top = NSScreen.screens.first?.frame.maxY else { return }
        locating = true
        let pointer = CGPoint(x: anchor.pointer.x, y: top - anchor.pointer.y)
        locateQueue.async { [weak self] in
            let rect = locator.locate(cursor: pointer, primaryTop: top)
            DispatchQueue.main.async {
                guard let self = self, self.locator === locator else { return }
                self.locating = false
                guard let rect = rect, let screen = NSScreen.screens.max(by: {
                    $0.frame.overlapArea(rect) < $1.frame.overlapArea(rect)
                }), screen.frame.intersects(rect) else { return }
                if self.anchor.player != rect || self.anchor.screen != screen.visibleFrame {
                    self.anchor.screen = screen.visibleFrame
                    self.anchor.player = rect
                    self.onChange()
                }
            }
        }
    }

    func pause() {
        timer?.invalidate()
        timer = nil
        locating = false
        locator = nil
    }
    deinit { pause() }
}

private extension NSRect {
    func overlapArea(_ other: NSRect) -> CGFloat {
        let common = intersection(other)
        return common.isNull ? 0 : common.width * common.height
    }
}
