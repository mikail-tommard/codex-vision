import AppKit

// The two palettes have separate day and night inks. Choosing white or
// black text also selects a readable background when necessary.
struct ReplyTheme: Equatable {
    enum Paper: String, CaseIterable {
        case light, cream, green, blue, dark, black
        var title: String {
            switch self {
            case .light: return "Светлый"
            case .cream: return "Кремовый"
            case .green: return "Зелёный"
            case .blue: return "Синий"
            case .dark: return "Графитовый"
            case .black: return "Чёрный"
            }
        }
        var dark: Bool { self == .blue || self == .dark || self == .black }
        var color: NSColor {
            switch self {
            case .light: return NSColor(srgbRed: 0.985, green: 0.991, blue: 1, alpha: 0.91)
            case .cream: return NSColor(srgbRed: 1, green: 0.97, blue: 0.88, alpha: 0.98)
            case .green: return NSColor(srgbRed: 0.77, green: 0.98, blue: 0.82, alpha: 0.99)
            case .blue: return NSColor(srgbRed: 0.05, green: 0.16, blue: 0.34, alpha: 0.98)
            case .dark: return NSColor(srgbRed: 0.085, green: 0.105, blue: 0.15, alpha: 0.98)
            case .black: return .black
            }
        }
    }

    enum Ink: String, CaseIterable {
        case auto, white, black, blue, green, yellow, pink
        var title: String {
            switch self {
            case .auto: return "Автоматически"
            case .white: return "Белый"
            case .black: return "Чёрный"
            case .blue: return "Синий"
            case .green: return "Зелёный"
            case .yellow: return "Жёлтый"
            case .pink: return "Розовый"
            }
        }
    }

    enum Size: String, CaseIterable {
        case small = "Мелкий", normal = "Обычный", large = "Крупный"
        var offset: CGFloat { self == .small ? -1.5 : (self == .large ? 3.5 : 0) }
    }

    enum Change: Equatable {
        case paper(Paper), ink(Ink), size(Size), reset
        static func parse(_ raw: String) -> Change? {
            guard raw.utf8.count <= 160 else { return nil }
            let phrase = raw.lowercased().replacingOccurrences(of: "ё", with: "е")
                .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!")))
            if ["сбрось цвета ответов","верни стандартные цвета ответов","reset reply colors"].contains(phrase) {
                return .reset
            }
            switch phrase {
            case "увеличь текст ответа", "сделай текст ответа крупнее", "сделай шрифт ответа больше": return .size(.large)
            case "уменьши текст ответа", "сделай текст ответа мельче", "сделай шрифт ответа меньше": return .size(.small)
            case "верни обычный размер текста ответа", "обычный размер текста ответа": return .size(.normal)
            default: break
            }
            for prefix in ["сделай фон ответа ", "сделай фон ответов ", "фон ответа ", "set reply background to ", "make the reply background "] where phrase.hasPrefix(prefix) {
                switch phrase.dropFirst(prefix.count) {
                case "светлым", "светлый", "белым", "белый", "white", "light": return .paper(.light)
                case "кремовым", "кремовый", "cream": return .paper(.cream)
                case "зеленым", "зеленый", "green": return .paper(.green)
                case "синим", "синий", "blue": return .paper(.blue)
                case "темным", "темный", "графитовым", "dark": return .paper(.dark)
                case "черным", "черный", "black": return .paper(.black)
                default: return nil
                }
            }
            for prefix in ["сделай текст ответа ", "сделай текст ответов ", "текст ответа ", "set reply text to ", "make the reply text "] where phrase.hasPrefix(prefix) {
                switch phrase.dropFirst(prefix.count) {
                case "белым", "белый", "white": return .ink(.white)
                case "черным", "черный", "black": return .ink(.black)
                case "желтым", "желтый", "yellow": return .ink(.yellow)
                case "синим", "синий", "blue": return .ink(.blue)
                case "зеленым", "зеленый", "green": return .ink(.green)
                case "розовым", "розовый", "pink": return .ink(.pink)
                default: return nil
                }
            }
            return nil
        }
    }

    private(set) var paper = Paper.light
    private(set) var ink = Ink.auto
    private(set) var size = Size.normal
    init(settings: UserDefaults? = nil) {
        if let value = settings?.string(forKey: "replyPaper"), let paper = Paper(rawValue: value) { self.paper = paper }
        if let value = settings?.string(forKey: "replyInk"), let ink = Ink(rawValue: value) { apply(.ink(ink)) }
        if let value = settings?.string(forKey: "replySize"), let size = Size(rawValue: value) { self.size = size }
    }

    mutating func apply(_ change: Change) {
        switch change {
        case .reset: paper = .light; ink = .auto
        case .size(let value): size = value
        case .paper(let value):
            paper = value
            if (value.dark && ink == .black) || (!value.dark && (ink == .white || ink == .yellow)) { ink = .auto }
        case .ink(let value):
            ink = value
            if (value == .yellow || value == .white) && !paper.dark { paper = .dark }
            if value == .black && paper.dark { paper = .light }
        }
    }

    var text: NSColor {
        switch ink {
        case .auto: return paper.dark ? .white : Paint.ink
        case .white: return .white
        case .black: return .black
        case .blue: return paper.dark ? NSColor(srgbRed: 0.56, green: 0.82, blue: 1, alpha: 1) : NSColor(srgbRed: 0, green: 0.23, blue: 0.64, alpha: 1)
        case .green: return paper.dark ? NSColor(srgbRed: 0.52, green: 0.98, blue: 0.73, alpha: 1) : NSColor(srgbRed: 0, green: 0.35, blue: 0.21, alpha: 1)
        case .yellow: return NSColor(srgbRed: 1, green: 0.88, blue: 0.38, alpha: 1)
        case .pink: return paper.dark ? NSColor(srgbRed: 1, green: 0.70, blue: 0.84, alpha: 1) : NSColor(srgbRed: 0.61, green: 0.05, blue: 0.32, alpha: 1)
        }
    }
    var link: NSColor {
        paper.dark ? NSColor(srgbRed: 0.48, green: 0.83, blue: 1, alpha: 1) : NSColor(srgbRed: 0.045, green: 0.33, blue: 0.78, alpha: 1)
    }
    var secondary: NSColor {
        paper.dark ? NSColor(srgbRed: 0.79, green: 0.85, blue: 0.95, alpha: 1) : NSColor(srgbRed: 0.25, green: 0.32, blue: 0.42, alpha: 1)
    }
}

struct UsageWindow: Decodable, Equatable {
    let usedPercent, windowDurationMins: Int
    let resetsAt: Int64

    func valid(at date: Date) -> Bool {
        (0...100).contains(usedPercent) && windowDurationMins > 0 && (resetsAt == 0 || Double(resetsAt) > date.timeIntervalSince1970)
    }
    var title: String {
        let mins = windowDurationMins
        let interval = mins == 10080 ? "Неделя" : (mins % 60 == 0 ? "\(mins / 60) ч" : "\(mins) мин")
        return "\(interval) · использовано \(usedPercent)%"
    }
    var resetText: String? {
        guard resetsAt > 0 else { return nil }
        return "Обновление " + DateFormatter.localizedString(from: Date(timeIntervalSince1970: Double(resetsAt)),
                                                             dateStyle: .short, timeStyle: .short)
    }
}

// An accessory-only application has no Edit menu to handle these commands.
private final class InstructionEditor: NSTextView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.keyCode {
        case 0: selectAll(nil)
        case 7: cut(nil)
        case 8: copy(nil)
        case 9: pasteAsPlainText(nil)
        case 6: undoManager?.undo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

enum LivePreferences {
    static func edit(_ value: String) -> String? {
        let alert = NSAlert()
        alert.messageText = "Персональные инструкции"
        let help = "Например, «Отвечай кратко. Для писем предпочитай Apple Mail». Текст хранится на этом Mac и передаётся Codex с запросами. Не указывайте пароли. Изменение начнёт новый диалог."
        alert.informativeText = help
        let box = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: 154))
        box.borderType = .bezelBorder
        box.hasVerticalScroller = true
        let editor = InstructionEditor(frame: NSRect(origin: .zero, size: box.contentSize))
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.textContainerInset = NSSize(width: 6, height: 7)
        editor.font = .systemFont(ofSize: 14)
        editor.string = value
        editor.setAccessibilityLabel("Ваши предпочтения")
        box.documentView = editor
        alert.accessoryView = box
        alert.addButton(withTitle: "Сохранить")
        alert.addButton(withTitle: "Отмена").keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = editor
        alert.window.sharingType = .none
        while alert.runModal() == .alertFirstButtonReturn {
            let text = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.utf8.count <= 4096 { return text }
            alert.informativeText = "Сократите текст до 4096 байт. Сейчас \(text.utf8.count)."
        }
        return nil
    }

    static func changeShortcut(_ shortcuts: Shortcuts, settings: UserDefaults) {
        let alert = NSAlert()
        alert.messageText = "Вызов панели"
        alert.informativeText = "Сейчас — \(shortcuts.label). Выберите свободное сочетание. Буквы соответствуют английской раскладке. Одиночная Fn вернёт исходное поведение."
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 285, height: 32))
        let modifiers = NSPopUpButton(frame: NSRect(x: 0, y: 2, width: 135, height: 28))
        let keys = NSPopUpButton(frame: NSRect(x: 142, y: 2, width: 143, height: 28))
        modifiers.addItems(withTitles: PanelShortcut.modifiers.map { $0.0 })
        keys.addItems(withTitles: PanelShortcut.keys.map { $0.0 })
        modifiers.setAccessibilityLabel("Модификаторы")
        keys.setAccessibilityLabel("Клавиша")
        if let shortcut = shortcuts.shortcut {
            modifiers.selectItem(at: PanelShortcut.modifiers.firstIndex { $0.1 == shortcut.flags } ?? 0)
            keys.selectItem(at: PanelShortcut.keys.firstIndex { $0.1 == Int(shortcut.code) } ?? 0)
        }
        form.addSubview(modifiers)
        form.addSubview(keys)
        alert.accessoryView = form
        alert.addButton(withTitle: "Сохранить")
        alert.addButton(withTitle: "Отмена").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Вернуть Fn")
        while true {
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                let flags = PanelShortcut.modifiers[modifiers.indexOfSelectedItem].1
                let code = UInt32(PanelShortcut.keys[keys.indexOfSelectedItem].1)
                guard let choice = PanelShortcut(flags: flags, code: code) else { return }
                if shortcuts.configure(choice) {
                    settings.set(choice.stored, forKey: "panelShortcut")
                    return
                }
                alert.informativeText = "Не удалось назначить \(choice.label). Выберите другое сочетание. Сейчас работает \(shortcuts.label)."
            case .alertThirdButtonReturn:
                if shortcuts.configure(nil) { settings.removeObject(forKey: "panelShortcut") }
                return
            default: return
            }
        }
    }
}

extension UsageWindow {
    func warning(at date: Date, settings: UserDefaults) -> (title: String, key: String, stamp: String)? {
        guard valid(at: date), resetsAt > 0, usedPercent >= 50 else { return nil }
        let key = "usageConfirmation.\(windowDurationMins)"
        let threshold = usedPercent >= 100 ? 100 : 50
        let stamp = "\(resetsAt)/\(threshold)"
        if settings.string(forKey: key) == stamp || settings.string(forKey: key) == "\(resetsAt)/100" { return nil }
        return (title, key, stamp)
    }
}

struct AccessState: Equatable {
    let screen, control: Bool
    let microphone: String
    static var current: Self {
        Self(screen: CGPreflightScreenCaptureAccess(), control: AXIsProcessTrusted(), microphone: Voice.microphoneAccess)
    }
    var complete: Bool { screen && control }
    func message(guide: Bool) -> String {
        let status = "Запись экрана — \(screen ? "есть" : "нет"). Управление Mac — \(control ? "есть" : "нет"). Микрофон — \(microphone)."
        let next = complete
            ? (guide ? "Для кликов выберите «Управлять Mac…» в меню слева." : "Включено управление Mac.")
            : "Проверьте Codex Vision в разделе «Конфиденциальность и безопасность». Если переключатели уже включены, перезапустите панель. Для добавления вручную выберите «Показать эту сборку в Finder»."
        return status + "\n\n" + next
    }
}
