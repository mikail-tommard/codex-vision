import AppKit

// Keep newly confirmed words in order. A long result is paged from its
// beginning instead of truncating the words the user has not yet read.
struct TranslationPages {
    private struct Chunk {
        let id: Int
        var text: String
        var draft: Bool
    }
    private var seen = [Int: String]()
    private var queue = [Chunk]()
    var pending: Bool { !queue.isEmpty }
    var count: Int { queue.count }

    mutating func receive(_ transcript: PlaybackTranscript) {
        let ids = Set(transcript.lines.map(\.id))
        seen = seen.filter { ids.contains($0.key) }
        queue.removeAll { !ids.contains($0.id) }
        for line in transcript.lines {
            let previous = seen[line.id] ?? ""
            seen[line.id] = line.text
            let delta = line.text.hasPrefix(previous) ? String(line.text.dropFirst(previous.count)) : line.text
            if queue.last?.id == line.id {
                queue[queue.count - 1].text += delta
                queue[queue.count - 1].draft = line.draft
            } else if delta.contains(where: { $0.isLetter || $0.isNumber }) {
                let part = delta.drop(while: { $0.isWhitespace || ",.;:!?".contains($0) })
                queue.append(Chunk(id: line.id, text: String(part), draft: line.draft))
            }
        }
    }

    mutating func next(fits: (String) -> Bool) -> String? {
        guard !queue.isEmpty else { return nil }
        var chunk = queue.removeFirst()
        var words = chunk.text.split(separator: " ")
        var n = words.count
        while n > 1 && !fits(words.prefix(n).joined(separator: " ") + "…") { n -= 1 }
        var page = words.prefix(n).joined(separator: " ")
        words.removeFirst(n)
        if !fits(page + "…") {
            var size = page.count
            while size > 1 && !fits(String(page.prefix(size)) + "…") { size -= 1 }
            chunk.text = String(page.dropFirst(size)) + (words.isEmpty ? "" : " " + words.joined(separator: " "))
            page = String(page.prefix(size))
        } else {
            chunk.text = words.joined(separator: " ")
        }
        if !chunk.text.isEmpty { queue.insert(chunk, at: 0) }
        if chunk.draft || !chunk.text.isEmpty {
            if let end = page.last, ",;:".contains(end) { page.removeLast() }
            return page + "…"
        }
        return page
    }
}

enum CaptionSource: Equatable {
    case media, microphone, translation(VideoTranslation)

    var waiting: String {
        switch self {
        case .media: return "Жду речь из видео…"
        case .microphone: return "Говорите…"
        case .translation: return "Жду речь для перевода…"
        }
    }

    func title(_ language: String) -> String {
        let code = language == "en-US" ? "EN" : "RU"
        switch self {
        case .media: return "Субтитры · " + code
        case .microphone: return "Моя речь · " + code
        case .translation(let pair): return pair == .toRussian ? "Перевод · EN → RU" : "Перевод · RU → EN"
        }
    }
}

private final class SubtitleSurface: NSView {
    var onDrag: () -> Void = {}
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let found = super.hitTest(point) else { return nil }
        return found is NSButton ? found : self
    }
    override func mouseDown(with event: NSEvent) {
        let start = window?.frame.origin
        window?.performDrag(with: event)
        if window?.frame.origin != start { onDrag() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
}

// Compact two-line display for a movie, screen location, or pointer. The
// expandable transcript under the main panel is still available on request.
final class SubtitleStrip: FloatingPanel {
    private let words = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let close = panelButton("xmark", "Скрыть субтитры", 11)
    private var last = ""
    private var lastTime: TimeInterval?
    private var timer: Timer?
    private var reading: Timer?
    private var pages = TranslationPages()
    private var layout: (SubtitleAnchor, NSRect)?
    private var waiting = true
    private var source = CaptionSource.media
    private var displayLanguage = "ru-RU"
    var onHide: () -> Void = {}
    var onDrag: (NSRect) -> Void = { _ in }
    var rendered: String { words.stringValue }

    init() {
        let size = NSSize(width: 350, height: 54)
        super.init(size: size)
        title = "Субтитры Codex Vision"
        level = .floating
        let surface = SubtitleSurface(frame: NSRect(origin: .zero, size: size))
        contentView = surface
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 16
        surface.layer?.cornerCurve = .continuous
        surface.layer?.backgroundColor = NSColor(srgbRed: 0.045, green: 0.052, blue: 0.078, alpha: 0.88).cgColor
        surface.layer?.masksToBounds = true
        surface.onDrag = { [weak self] in if let self = self { self.onDrag(self.frame) } }
        icon.contentTintColor = NSColor(srgbRed: 0.49, green: 0.74, blue: 1, alpha: 1)
        close.contentTintColor = NSColor.white.withAlphaComponent(0.65)
        close.target = self
        close.action = #selector(hideCaptions)
        words.maximumNumberOfLines = 2
        words.lineBreakMode = .byWordWrapping
        words.cell?.wraps = true
        words.cell?.isScrollable = false
        surface.addSubview(icon)
        surface.addSubview(close)
        surface.addSubview(words)
    }

    @objc private func hideCaptions() { onHide() }

    func update(_ transcript: PlaybackTranscript, source: CaptionSource, placement: SubtitleAnchor, avoiding: NSRect) {
        displayLanguage = transcript.language
        let latest = transcript.lines.last
        if source != self.source || latest == nil {
            reading?.invalidate()
            reading = nil
            pages = TranslationPages()
        }
        if case .translation = source, latest != nil {
            layout = (placement, avoiding)
            pages.receive(transcript)
            if reading == nil { advance(source) }
            return
        }
        let phrase = latest.map { $0.text + ($0.draft ? "…" : "") } ?? source.waiting
        present(phrase, time: latest?.heardAt, source: source, placement: placement, avoiding: avoiding)
    }

    private func advance(_ source: CaptionSource) {
        reading = nil
        guard let (placement, avoid) = layout, pages.pending else { return }
        let (width, font, attributes) = Self.style(placement, waiting: false)
        let height = ceil(NSLayoutManager().defaultLineHeight(for: font)) * 2 + 3
        guard let phrase = pages.next(fits: { text in
            (text as NSString).boundingRect(with: NSSize(width: width, height: 10000),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes).height <= height
        }) else { return }
        present(phrase, time: ProcessInfo.processInfo.systemUptime, source: source, placement: placement, avoiding: avoid)
        let duration = min(3.8, max(1.35, Double(phrase.count) / (pages.count > 1 ? 25 : 19)))
        reading = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            self?.advance(source)
        }
    }

    private func present(_ phrase: String, time: TimeInterval?, source: CaptionSource,
                         placement: SubtitleAnchor, avoiding: NSRect) {
        let changed = phrase != last || self.source != source || time != lastTime
        let expired = time == nil && lastTime != nil && self.source == source
        self.source = source
        last = phrase
        lastTime = time
        waiting = time == nil
        let label = source.title(displayLanguage)
        words.setAccessibilityLabel(label)
        icon.toolTip = label
        icon.image = symbol(source == .media ? "waveform" : source == .microphone ? "mic.fill" : "globe", 16, .semibold)
        let hint = source == .microphone ? "Остановить диктовку" : "Скрыть субтитры"
        close.toolTip = hint
        close.setAccessibilityLabel(hint)
        place(placement, avoiding: avoiding)
        if expired {
            timer?.invalidate()
            orderOut(nil)
        } else if changed {
            if !isVisible { orderFrontRegardless() }
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 5.5, repeats: false) { [weak self] _ in
                self?.orderOut(nil)
            }
        }
    }

    private static func style(_ placement: SubtitleAnchor, waiting: Bool) -> (CGFloat, NSFont, [NSAttributedString.Key: Any]) {
        let limit = max(120, placement.width - 86)
        let font = NSFont.systemFont(ofSize: waiting ? 17 : (limit < 400 ? 18 : 22), weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 1.5
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor.white.withAlphaComponent(waiting ? 0.8 : 1),
            .paragraphStyle: paragraph
        ]
        return (limit, font, attrs)
    }

    func place(_ placement: SubtitleAnchor, avoiding panel: NSRect) {
        layout = (placement, panel)
        let (limit, font, attrs) = Self.style(placement, waiting: waiting)
        let line = ceil(NSLayoutManager().defaultLineHeight(for: font))
        func measure(_ text: String) -> NSSize {
            (text as NSString).boundingRect(with: NSSize(width: limit, height: 10000),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs).size
        }
        // Keep the newest whole words. Work backwards only as far as the
        // visible two lines, even for long, uninterrupted monologues.
        var phrase = last
        let maximum = line * 2 + 3
        if measure(phrase).height > maximum {
            let parts = last.split(separator: " ")
            var lo = 1, hi = max(1, parts.count)
            while lo < hi {
                let count = (lo + hi + 1) / 2
                if measure("…" + parts.suffix(count).joined(separator: " ")).height <= maximum { lo = count }
                else { hi = count - 1 }
            }
            phrase = "…" + parts.suffix(lo).joined(separator: " ")
            while measure(phrase).height > maximum && phrase.count > 2 {
                phrase = "…" + phrase.suffix(phrase.count - 2)
            }
        }
        let measured = measure(phrase)
        let width = min(placement.width, max(184, ceil(measured.width) + 86))
        let height = max(48, ceil(measured.height) + 24)
        let destination = placement.frame(for: NSSize(width: width, height: height), avoiding: panel)
        if frame != destination { setFrame(destination, display: false) }
        icon.frame = NSRect(x: 14, y: floor((height - 20) / 2), width: 20, height: 20)
        close.setFrameOrigin(NSPoint(x: width - 37, y: floor((height - 28) / 2)))
        words.frame = NSRect(x: 39, y: 10, width: width - 78, height: height - 20)
        words.attributedStringValue = NSAttributedString(string: phrase, attributes: attrs)
    }

    deinit { timer?.invalidate(); reading?.invalidate() }
}
