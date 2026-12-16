import AppKit

// The local caption stream and Codex replies have independent lifetimes.
// Reuse this panel and its text storage across recognition revisions.
final class CaptionCard: FloatingPanel {
    private static let compact = NSSize(width: 432, height: 108)
    private let heading = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let text = NSTextView()
    private let expand = panelButton("arrow.up.left.and.arrow.down.right", "Развернуть расшифровку", 12)
    private let close = panelButton("xmark", "Скрыть субтитры", 11)
    private let jump = panelButton("arrow.down.to.line", "К последним словам", 12)
    private(set) var expanded = false
    private var changing = false

    var onHide: () -> Void = {}
    var onResize: () -> Void = {}
    var rendered: String { text.string }

    init() {
        let size = Self.compact
        super.init(size: size)
        title = "Субтитры Codex Vision"
        level = .floating
        let glass = Glass(size: size, radius: 18, border: false)
        contentView = glass
        // Keep legible contrast over both dark and light movie frames.
        let tint = NSView(frame: glass.bounds)
        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor(srgbRed: 0.96, green: 0.975, blue: 1, alpha: 0.78).cgColor
        tint.autoresizingMask = [.width, .height]
        glass.addSubview(tint)
        let icon = NSImageView(frame: NSRect(x: 16, y: size.height - 26, width: 16, height: 16))
        icon.image = symbol("waveform", 12, .semibold)
        icon.contentTintColor = Paint.blue
        icon.autoresizingMask = [.minYMargin]
        glass.addSubview(icon)
        heading.frame = NSRect(x: 37, y: size.height - 26, width: size.width - 146, height: 16)
        heading.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        heading.textColor = Paint.ink.withAlphaComponent(0.75)
        heading.autoresizingMask = [.minYMargin]
        glass.addSubview(heading)
        for (index, item) in [close, expand, jump].enumerated() {
            item.setFrameOrigin(NSPoint(x: size.width - 36 - CGFloat(index) * 28, y: size.height - 32))
            item.autoresizingMask = [.minYMargin]
            item.target = self
            item.contentTintColor = Paint.ink.withAlphaComponent(0.72)
            glass.addSubview(item)
        }
        close.action = #selector(hideCaptions)
        expand.action = #selector(toggleHeight)
        jump.action = #selector(followLatest)
        jump.isHidden = true
        scroll.frame = NSRect(x: 18, y: 13, width: size.width - 36, height: size.height - 48)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.autoresizingMask = [.width, .height]
        text.frame = NSRect(origin: .zero, size: scroll.contentSize)
        text.isEditable = false
        text.isSelectable = true
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.drawsBackground = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.setAccessibilityLabel("Текст из звука компьютера")
        scroll.documentView = text
        glass.addSubview(scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    private var atEnd: Bool {
        text.bounds.height - scroll.documentVisibleRect.maxY <= 3
    }

    @objc private func scrolled() {
        if !changing { jump.isHidden = atEnd }
    }

    @objc private func hideCaptions() { onHide() }

    @objc private func toggleHeight() {
        setExpanded(!expanded)
    }

    func setExpanded(_ value: Bool) {
        guard expanded != value else { return }
        let follow = atEnd
        expanded = value
        let hint = expanded ? "Свернуть расшифровку" : "Развернуть расшифровку"
        expand.toolTip = hint
        expand.setAccessibilityLabel(hint)
        expand.image = symbol(expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", 12)
        setContentSize(NSSize(width: Self.compact.width, height: expanded ? 248 : Self.compact.height))
        onResize()
        if follow { followLatest() }
    }

    @objc func followLatest() {
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: max(0, text.bounds.height - clip.bounds.height)))
        scroll.reflectScrolledClipView(clip)
        jump.isHidden = true
    }

    func update(_ transcript: PlaybackTranscript, source: CaptionSource = .media) {
        heading.stringValue = source.title(transcript.language)
        let hint = source == .microphone ? "Остановить диктовку" : "Скрыть субтитры"
        close.toolTip = hint
        close.setAccessibilityLabel(hint)
        text.setAccessibilityLabel(source == .microphone ? "Текст с микрофона" : "Текст из звука компьютера")
        let empty = transcript.lines.isEmpty
        let words = empty ? source.waiting : transcript.readable
        guard words != text.string else { return }
        let selection = text.selectedRange()
        let follow = (text.string.isEmpty || atEnd) && selection.length == 0
        let before = scroll.contentView.bounds.origin
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = 20
        paragraph.maximumLineHeight = 20
        paragraph.lineBreakMode = .byWordWrapping
        let content = NSMutableAttributedString(string: words, attributes: [
            .font: NSFont.systemFont(ofSize: 15.5, weight: .medium),
            .foregroundColor: empty ? Paint.ink.withAlphaComponent(0.64) : Paint.ink,
            .paragraphStyle: paragraph
        ])
        if transcript.lines.last?.draft == true {
            content.addAttribute(.foregroundColor, value: Paint.blue, range: NSRange(location: content.length - 1, length: 1))
        }
        changing = true
        text.textStorage?.setAttributedString(content)
        if let container = text.textContainer, let manager = text.layoutManager {
            manager.ensureLayout(for: container)
            let height = max(scroll.contentSize.height, ceil(manager.usedRect(for: container).height))
            text.setFrameSize(NSSize(width: scroll.contentSize.width, height: height))
        }
        if follow {
            followLatest()
        } else {
            if NSMaxRange(selection) <= content.length { text.setSelectedRange(selection) }
            scroll.contentView.scroll(to: before)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        changing = false
        scrolled()
    }
}
