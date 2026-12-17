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
    private let registration = HotKeyRegistration()
    var label: String { registration.shortcut?.label ?? "Fn" }
    var shortcut: PanelShortcut? { registration.shortcut }
    func configure(_ value: PanelShortcut?) -> Bool {
        gesture.cancel()
        registration.onToggle = { [weak self] in self?.toggle() }
        return registration.set(value)
    }

    private func keyGesture(_ event: NSEvent) {
        guard shortcut == nil, NSApp.modalWindow == nil else { gesture.cancel(); return }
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
            if NSApp.modalWindow != nil { return event }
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

// Physical ANSI key positions stay the same on Russian and Latin layouts.
// Fn remains a solitary gesture; regular combinations are reserved by macOS.
struct PanelShortcut: Equatable {
    static let modifiers: [(String, UInt32)] = [
        ("⌃⌥", UInt32(controlKey | optionKey)), ("⌥⌘", UInt32(optionKey | cmdKey)),
        ("⌃⇧", UInt32(controlKey | shiftKey)), ("⌃⌘", UInt32(controlKey | cmdKey)),
        ("⇧⌘", UInt32(shiftKey | cmdKey)), ("⌃⌥⌘", UInt32(controlKey | optionKey | cmdKey))
    ]
    static let keys: [(String, Int)] = [
        ("Пробел", kVK_Space), ("A", kVK_ANSI_A), ("B", kVK_ANSI_B), ("C", kVK_ANSI_C),
        ("D", kVK_ANSI_D), ("E", kVK_ANSI_E), ("F", kVK_ANSI_F), ("G", kVK_ANSI_G),
        ("H", kVK_ANSI_H), ("I", kVK_ANSI_I), ("J", kVK_ANSI_J), ("K", kVK_ANSI_K),
        ("L", kVK_ANSI_L), ("M", kVK_ANSI_M), ("N", kVK_ANSI_N), ("O", kVK_ANSI_O),
        ("P", kVK_ANSI_P), ("Q", kVK_ANSI_Q), ("R", kVK_ANSI_R), ("S", kVK_ANSI_S),
        ("T", kVK_ANSI_T), ("U", kVK_ANSI_U), ("V", kVK_ANSI_V), ("W", kVK_ANSI_W),
        ("X", kVK_ANSI_X), ("Y", kVK_ANSI_Y), ("Z", kVK_ANSI_Z)
    ]
    let flags: UInt32
    let code: UInt32
    var label: String {
        let prefix = Self.modifiers.first { $0.1 == flags }?.0 ?? ""
        return prefix + (Self.keys.first { $0.1 == Int(code) }?.0 ?? "")
    }
    var stored: String { "\(flags)/\(code)" }

    init?(flags: UInt32, code: UInt32) {
        guard Self.modifiers.contains(where: { $0.1 == flags }),
              Self.keys.contains(where: { $0.1 == Int(code) }) else { return nil }
        self.flags = flags
        self.code = code
    }
    init?(stored: String) {
        let parts = stored.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let flags = UInt32(parts[0]), let code = UInt32(parts[1]) else { return nil }
        self.init(flags: flags, code: code)
    }
}

private final class HotKeyRegistration {
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var currentID: UInt32 = 0
    private static let signature: OSType = 0x43564C56 // CVLV
    private(set) var shortcut: PanelShortcut?
    var onToggle: () -> Void = {}

    private func received(_ event: EventRef) -> OSStatus {
        var key = EventHotKeyID()
        guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
              key.signature == Self.signature, key.id == currentID, hotKey != nil else {
            return OSStatus(eventNotHandledErr)
        }
        if NSApp.modalWindow == nil { onToggle() }
        return noErr
    }

    func set(_ newValue: PanelShortcut?) -> Bool {
        guard shortcut != newValue else { return true }
        var replacement: EventHotKeyRef?
        if let value = newValue {
            if handler == nil {
                var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
                let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
                    guard let event = event, let user = user else { return OSStatus(eventNotHandledErr) }
                    return Unmanaged<HotKeyRegistration>.fromOpaque(user).takeUnretainedValue().received(event)
                }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
                guard result == noErr else { return false }
            }
            let key = EventHotKeyID(signature: Self.signature, id: currentID &+ 1)
            guard RegisterEventHotKey(value.code, value.flags, key, GetApplicationEventTarget(), 0, &replacement) == noErr else {
                return false
            }
        }
        if let old = hotKey { UnregisterEventHotKey(old) }
        currentID &+= 1
        hotKey = replacement
        shortcut = newValue
        return true
    }

    deinit {
        if let key = hotKey { UnregisterEventHotKey(key) }
        if let handler = handler { RemoveEventHandler(handler) }
    }
}
