import AppKit
import Carbon.HIToolbox

// A solitary Fn release toggles the panel. Keep Fn + arrow, media keys,
// other modifiers and long holds available for their ordinary macOS uses.
struct FnGesture {
    private var pressed: TimeInterval?
    mutating func cancel() { pressed = nil }
    mutating func changed(isFn: Bool, down: Bool, otherModifiers: Bool, time: TimeInterval) -> Bool {
        guard isFn && !otherModifiers else { cancel(); return false }
        if down {
            pressed = time
            return false
        }
        defer { cancel() }
        guard let start = pressed else { return false }
        return time >= start && time - start <= 0.65
    }
}

// Passive monitors never suppress another app's keys or forward their content.
final class Shortcuts {
    var toggle: () -> Void = {}
    var edit: () -> Void = {}
    var stop: () -> Void = {}
    var takeover: () -> Void = {}
    var helperPID: () -> pid_t? = { nil }
    var watching = false
    var approving = false
    private var gesture = FnGesture()
    private var global: Any?
    private var local: Any?
    private var lastEscape = -1.0
    let label = "Fn"

    private func keyGesture(_ event: NSEvent) {
        if event.type != .flagsChanged {
            if event.type != .mouseMoved { gesture.cancel() }
            return
        }
        let flags = event.modifierFlags
        let single = gesture.changed(isFn: event.keyCode == kVK_Function, down: flags.contains(.function),
                                     otherModifiers: !flags.intersection([.command, .option, .control, .shift]).isEmpty,
                                     time: event.timestamp)
        if single { toggle() }
    }

    func install() {
        let mask: NSEvent.EventTypeMask = [.keyDown, .flagsChanged, .systemDefined, .leftMouseDown,
                                           .rightMouseDown, .otherMouseDown, .leftMouseDragged, .scrollWheel]
        local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            if Self.generatedByHelper(source: event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) ?? -1,
                                      helper: self?.helperPID()) { return nil }
            self?.keyGesture(event)
            if event.type == .keyDown && event.keyCode == kVK_Escape && !event.isARepeat {
                self?.escape(event.timestamp)
                return nil
            }
            return event
        }
        global = NSEvent.addGlobalMonitorForEvents(matching: mask.union(.mouseMoved)) { [weak self] event in
            self?.outside(event)
        }
    }

    private func escape(_ timestamp: Double) {
        if timestamp - lastEscape < 1 { lastEscape = -1; stop() }
        else { lastEscape = timestamp }
    }

    static func generatedByHelper(source: Int64, helper: pid_t?) -> Bool {
        guard let helper = helper, helper > 0 else { return false }
        return source == Int64(helper)
    }

    private func outside(_ event: NSEvent) {
        let source = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) ?? -1
        if Self.generatedByHelper(source: source, helper: helperPID()) { return }
        keyGesture(event)
        if event.type == .flagsChanged || event.type == .systemDefined { return }
        if event.type == .keyDown && event.keyCode == kVK_Escape {
            if !event.isARepeat { escape(event.timestamp) }
            return
        }
        guard watching else { return }
        // Per-action review uses the existing local osascript/AppKit dialog.
        if approving && NSWorkspace.shared.frontmostApplication?.executableURL?.lastPathComponent == "osascript" { return }
        if event.type == .mouseMoved && abs(event.deltaX) + abs(event.deltaY) < 1 { return }
        takeover()
    }

    deinit {
        if let m = global { NSEvent.removeMonitor(m) }
        if let m = local { NSEvent.removeMonitor(m) }
    }
}
