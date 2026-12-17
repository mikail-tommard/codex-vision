import AppKit

// One native text document per visible reply. The document can grow while
// the panel stays in place and the reader scrolls or selects earlier text.
final class ReplyCard: FloatingPanel {
    let scroll = NSScrollView()
    let text = NSTextView()
    private let tint = NSView()
    private let icon = NSImageView()
    var theme = ReplyTheme() { didSet { if theme != oldValue { dirty = true } } }
    private let heading = NSTextField(labelWithString: "")
    private let copyButton = panelButton("doc.on.doc", "Скопировать ответ", 13)
    private let expandButton = panelButton("arrow.up.left.and.arrow.down.right", "Развернуть ответ", 12)
    let resumeButton = NSButton(title: "Продолжить", target: nil, action: nil)
    var onResume: (() -> Void)?
    private let close = panelButton("xmark", "Закрыть ответ", 11)
    private var copied: Timer?
    private var message = ""
    private(set) var kind = ReplyContent.plain
    private var streaming = false
    private var dirty = true
    private var resetReading = true
    private var lastLimit = NSSize.zero
    private(set) var expanded = false
    var onClose: () -> Void = {}
    var onResize: () -> Void = {}

    init() {
        let size = NSSize(width: 392, height: 54)
        super.init(size: size)
        title = "Ответ Codex Vision"
        level = .floating
        let glass = Glass(size: size, radius: 18, border: false)
        contentView = glass
        tint.frame = glass.bounds
        tint.wantsLayer = true
        tint.autoresizingMask = [.width, .height]
        glass.addSubview(tint)
        icon.image = symbol("sparkles", 14, .semibold)
        icon.contentTintColor = Paint.blue
        heading.font = .systemFont(ofSize: 12.5, weight: .semibold)
        heading.textColor = Paint.ink.withAlphaComponent(0.82)
        copyButton.action = #selector(copyReply)
        expandButton.action = #selector(toggleSize)
        close.action = #selector(dismissReply)
        resumeButton.isHidden = true
        resumeButton.target = self
        resumeButton.action = #selector(resumeTask)
        resumeButton.bezelStyle = .rounded
        resumeButton.refusesFirstResponder = true
        resumeButton.toolTip = "Проверить окно и продолжить прерванную задачу"
        glass.addSubview(resumeButton)
        for button in [close, expandButton, copyButton] {
            button.target = self
            button.contentTintColor = Paint.ink.withAlphaComponent(0.68)
        }
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = true
        text.drawsBackground = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = false
        text.isVerticallyResizable = false
        text.setAccessibilityLabel("Текст ответа Codex Vision")
        scroll.documentView = text
        for view in [icon, heading, scroll, close, expandButton, copyButton] as [NSView] {
            glass.addSubview(view)
        }
    }

    func showing(_ value: String) -> Bool { kind == .plain && message == value }

    @objc private func resumeTask() {
        guard kind == .interrupted, !resumeButton.isHidden else { return }
        onResume?()
    }

    @objc private func dismissReply() { onClose() }

    @objc private func copyReply() {
        // Preserve the Markdown destinations, table and code when pasting.
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(message, forType: .string) else { return }
        copyButton.image = symbol("checkmark", 13, .semibold)
        copied?.invalidate()
        copied = Timer.scheduledTimer(withTimeInterval: 1.4, repeats: false) { [weak self] _ in
            self?.copyButton.image = symbol("doc.on.doc", 13)
        }
    }

    @objc func toggleSize() {
        expanded.toggle()
        let tip = expanded ? "Свернуть ответ" : "Развернуть ответ"
        expandButton.toolTip = tip
        expandButton.setAccessibilityLabel(tip)
        expandButton.image = symbol(expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", 12)
        dirty = true
        onResize()
    }

    func update(_ body: String, kind newKind: ReplyContent, streaming isStreaming: Bool) {
        guard message != body || kind != newKind || streaming != isStreaming else { return }
        if newKind != kind || !newKind.hasHeader || newKind == .sources { resetReading = true }
        if newKind != .interrupted { onResume = nil }
        kind = newKind
        message = body
        streaming = isStreaming
        dirty = true
    }

    func fit(in available: NSSize) {
        let header = kind.hasHeader
        let width = min(max(120, floor(available.width)), header ? (expanded ? 720 : 512) : 392)
        let limit = min(max(65, floor(available.height)), header ? (expanded ? 740 : 414) : 188)
        let bounds = NSSize(width: width, height: limit)
        guard dirty || bounds != lastLimit else { return }
        lastLimit = bounds
        dirty = false
        let y = scroll.documentVisibleRect.minY
        let readingFromEnd = y > 0 && text.frame.height - scroll.documentVisibleRect.maxY <= 4
        let selection = text.selectedRange()
        let selected = !resetReading && selection.length > 0 && NSMaxRange(selection) <= text.string.utf16.count
            ? (text.string as NSString).substring(with: selection) : nil
        let pad: CGFloat = header ? 19 : 16
        let top: CGFloat = header ? 44 : 13
        let interrupted = kind == .interrupted
        let bottom: CGFloat = interrupted ? 47 : (header ? 16 : 13)
        let column = width - (header ? 2 * pad : 52)
        let colors = header ? theme : ReplyTheme()
        tint.layer?.backgroundColor = colors.paper.color.cgColor
        icon.contentTintColor = colors.link
        heading.textColor = colors.secondary
        for button in [close, expandButton, copyButton] { button.contentTintColor = colors.secondary }
        text.linkTextAttributes = [.foregroundColor: colors.link,
                                   .underlineStyle: NSUnderlineStyle.single.rawValue,
                                   .underlineColor: colors.link.withAlphaComponent(0.5)]
        let body = ReplyMarkdown.render(message, kind: kind, width: column, streaming: streaming, theme: colors)
        text.textContainer?.containerSize = NSSize(width: column, height: .greatestFiniteMagnitude)
        text.textStorage?.setAttributedString(body)
        guard let layout = text.layoutManager, let container = text.textContainer else { return }
        layout.ensureLayout(for: container)
        let needed = ceil(layout.usedRect(for: container).maxY) + 2
        let height = min(limit, max(48, top + needed + bottom))
        let size = NSSize(width: width, height: height)
        if frame.size != size { setContentSize(size) }
        resumeButton.isHidden = !interrupted
        resumeButton.frame = NSRect(x: pad - 5, y: 7, width: min(width - 2 * pad, 130), height: 32)
        for item in [icon, heading, expandButton, copyButton] as [NSView] { item.isHidden = !header }
        heading.stringValue = kind == .sources ? "Проверка источников" : "Codex Vision"
        icon.frame = NSRect(x: pad, y: height - 31, width: 18, height: 18)
        heading.frame = NSRect(x: pad + 23, y: height - 31, width: max(0, width - 150), height: 18)
        for (index, button) in [close, expandButton, copyButton].enumerated() {
            button.setFrameOrigin(NSPoint(x: width - 37 - CGFloat(index * 29), y: height - 36))
        }
        scroll.frame = NSRect(x: pad, y: bottom, width: column, height: max(1, height - top - bottom))
        text.setFrameSize(NSSize(width: column, height: max(needed, scroll.contentSize.height)))
        if let selected = selected, NSMaxRange(selection) <= body.length,
           (body.string as NSString).substring(with: selection) == selected {
            text.setSelectedRange(selection)
        } else {
            text.setSelectedRange(NSRange(location: 0, length: 0))
        }
        let maxY = max(0, text.frame.height - scroll.contentSize.height)
        let target = resetReading ? 0 : (readingFromEnd && selected == nil ? maxY : min(y, maxY))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, target)))
        scroll.reflectScrolledClipView(scroll.contentView)
        resetReading = false
    }
}
