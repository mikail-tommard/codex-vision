import AppKit

func symbol(_ name: String, _ size: CGFloat, _ weight: NSFont.Weight = .medium) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: weight))
}

func panelButton(_ image: String, _ tip: String, _ size: CGFloat) -> NSButton {
    let b = NSButton(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
    b.title = ""
    b.image = symbol(image, size)
    b.isBordered = false
    b.imagePosition = .imageOnly
    b.contentTintColor = Paint.ink
    b.toolTip = tip
    b.setAccessibilityLabel(tip)
    b.focusRingType = .none
    b.refusesFirstResponder = true
    return b
}

final class Glass: NSVisualEffectView {
    private var radius: CGFloat
    init(size: NSSize, radius: CGFloat, border: Bool) {
        self.radius = radius
        super.init(frame: NSRect(origin: .zero, size: size))
        wantsLayer = true
        material = .popover
        blendingMode = .behindWindow
        state = .active
        layer?.masksToBounds = true
        layer?.cornerRadius = radius
        layer?.cornerCurve = .circular
        updateMask()
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.35).cgColor
        layer?.borderColor = (border ? Paint.blue.withAlphaComponent(0.76) : NSColor.white.withAlphaComponent(0.8)).cgColor
        layer?.borderWidth = border ? 1.6 : 1
    }
    required init?(coder: NSCoder) { fatalError() }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if maskImage?.size != newSize { updateMask() }
    }

    func pill(compact: Bool) {
        let next = bounds.height / 2
        layer?.borderWidth = compact ? 0.9 : 1.6
        guard next != radius else { return }
        radius = next
        layer?.cornerRadius = next
        updateMask()
    }

    private func updateMask() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        // The behind-window material has its own compositor surface. A layer
        // corner radius alone leaves a rectangular backdrop around the pill.
        maskImage = NSImage(size: bounds.size, flipped: false) { [radius] rect in
            NSColor.white.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
    }
    override var mouseDownCanMoveWindow: Bool { true }
}

// Only this visible strip can reveal the command field. The rest of the
// expanded window no longer intercepts clicks when the strip is showing.
private final class InputStrip: NSButton {
    var onHover: () -> Void = {}
    override func mouseEntered(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor, NSEvent.pressedMouseButtons == 0 else { return }
        onHover()
    }

    override func draw(_ dirtyRect: NSRect) {
        let bar = NSRect(x: bounds.midX - 16, y: bounds.midY - 2, width: 32, height: 4)
        Paint.blue.withAlphaComponent(0.83).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
    }
}

private final class Waveform: NSView {
    var onMute: () -> Void = {}
    override func mouseDown(with event: NSEvent) { onMute() }
    private var levels = [CGFloat](repeating: 0, count: 7)
    func add(_ value: CGFloat) {
        levels.removeFirst()
        levels.append(value)
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        Paint.blue.setFill()
        for (i, level) in levels.enumerated() {
            let h = 3 + min(1, level) * 17
            let bar = NSRect(x: 1 + CGFloat(i) * 3.6, y: (bounds.height - h) / 2, width: 2.2, height: h)
            NSBezierPath(roundedRect: bar, xRadius: 1.1, yRadius: 1.1).fill()
        }
    }
}

final class VisionPanel: FloatingPanel, NSTextFieldDelegate {
    enum LiveState { case off, starting, running }
    let field = NSTextField()
    let menuButton = panelButton("scope", "Режим и настройки", 15)
    let speechButton = panelButton("mic", "Включить или выключить микрофон  ⌘D", 16)
    let actionButton = panelButton("xmark", "Скрыть панель", 11)
    let liveButton = panelButton("stop.fill", "Остановить трансляцию и задачу", 8)
    let audioButton = panelButton("speaker.wave.2.fill", "Перестать слушать компьютер", 14)
    private let wave = Waveform()
    private let transcript = NSTextField(labelWithString: "")
    private var spokenText = ""
    let compactStatus = NSTextField(labelWithString: "")
    private let completion = NSImageView()
    private let activity = NSProgressIndicator()
    private static let inputSize = NSSize(width: 336, height: 46)
    private let inputStrip = InputStrip(frame: .zero)
    private var foldTimer: Timer?
    private var inputFrame = NSRect.zero
    private(set) var folded = false
    var hoverInput = false {
        didSet {
            if hoverInput { scheduleFold() } else { revealInput() }
        }
    }
    // Keep replies and captions in place when only the input changes size.
    private var anchorFrame: NSRect { folded ? inputFrame : frame }
    var replyTheme = ReplyTheme() {
        didSet { feedback?.theme = replyTheme; placeFeedback() }
    }
    private(set) var feedback: ReplyCard?
    private var dismissedAnswer: String?
    private(set) var captionCard: CaptionCard?
    private(set) var strip: SubtitleStrip?
    let videoPlacement = TextPlacement()
    let microphonePlacement = TextPlacement()
    let replyPlacement = TextPlacement()
    var captionPlacement: TextPlacement { dictating ? microphonePlacement : videoPlacement }
    var dictating = false {
        didSet {
            guard oldValue != dictating else { return }
            clearCaptions()
            setTranscript("")
            render()
        }
    }
    private let inset: CGFloat = 10
    var onSubmit: (String) -> Void = { _ in }
    var onDismiss: () -> Void = {}
    var onStop: () -> Void = {}
    var onVoice: () -> Void = {}
    var onEndLive: () -> Void = {}
    var onEndAudio: () -> Void = {}
    var onHideCaptions: () -> Void = {}
    var onMenu: (NSView) -> Void = { _ in }
    var onEdit: () -> Void = {}
    var guide = true { didSet { render() } }
    var scopeTitle = "" { didSet { render() } }
    var desktop = false { didSet { render() } }
    var live: LiveState = .off { didSet { render() } }
    var playback: ComputerAudio.State = .off {
        didSet {
            if playback == .off && !dictating { clearCaptions() }
            render()
        }
    }
    var busy = false { didSet { render() } }
    var takingNotes = false { didSet { render() } }
    var preparingVoice = false { didSet { render() } }
    var waitingForVoice = false { didSet { render() } }
    private let wakePhrase = "«Включи микрофон»"
    private var wakeHint: String { playback == .off ? "Жду " + wakePhrase : wakePhrase }
    private var showCompactMic: Bool { listening || preparingVoice || live != .off }
    var listening = false {
        didSet {
            if listening && !oldValue { releaseFocus() }
            render()
            if oldValue != listening { scheduleFold() }
        }
    }
    override var canBecomeKey: Bool { !listening && super.canBecomeKey }
    var status = "" { didSet { render() } }
    var position = "center"
    var didSnap: (String) -> Void = { _ in }

    init() {
        let size = Self.inputSize
        super.init(size: size)
        title = "Codex Vision"
        let glass = Glass(size: size, radius: size.height / 2, border: true)
        contentView = glass
        isMovableByWindowBackground = true
        menuButton.setFrameOrigin(NSPoint(x: 7, y: 9))
        menuButton.target = self
        menuButton.action = #selector(menuPressed)
        speechButton.target = self
        speechButton.action = #selector(voicePressed)
        actionButton.target = self
        actionButton.action = #selector(actionPressed)
        liveButton.frame = NSRect(x: size.width - 126, y: 12, width: 54, height: 22)
        liveButton.target = self
        liveButton.action = #selector(endLive)
        liveButton.wantsLayer = true
        liveButton.layer?.cornerRadius = 11
        liveButton.layer?.masksToBounds = true
        liveButton.imagePosition = .imageLeft
        liveButton.imageHugsTitle = true
        liveButton.contentTintColor = .white
        audioButton.target = self
        audioButton.action = #selector(endAudio)
        field.frame = NSRect(x: 40, y: 12, width: size.width - 110, height: 21)
        field.isBordered = false
        field.isBezeled = false
        field.focusRingType = .none
        field.drawsBackground = false
        field.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        field.textColor = Paint.ink
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        for placement in [videoPlacement, microphonePlacement, replyPlacement] {
            placement.onChange = { [weak self] in self?.placeFeedback() }
        }
        field.delegate = self
        field.setAccessibilityLabel("Ваша команда")
        field.target = self
        field.action = #selector(submit)
        transcript.frame = field.frame
        transcript.font = field.font
        transcript.textColor = Paint.ink
        transcript.lineBreakMode = .byTruncatingHead
        transcript.maximumNumberOfLines = 1
        compactStatus.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        compactStatus.textColor = Paint.ink
        compactStatus.maximumNumberOfLines = 1
        wave.frame = menuButton.frame
        wave.toolTip = "Выключить микрофон"
        wave.onMute = { [weak self] in
            if self?.listening == true { self?.onVoice() }
        }
        completion.image = symbol("checkmark.circle.fill", 16)
        completion.contentTintColor = .systemGreen
        completion.setAccessibilityLabel("Готово")
        completion.frame.size = NSSize(width: 16, height: 16)
        activity.style = .spinning
        activity.controlSize = .small
        activity.isDisplayedWhenStopped = false
        activity.frame = NSRect(x: 13, y: 15, width: 16, height: 16)
        inputStrip.title = ""
        inputStrip.isBordered = false
        inputStrip.focusRingType = .none
        inputStrip.refusesFirstResponder = true
        inputStrip.target = self
        inputStrip.action = #selector(stripPressed)
        inputStrip.setAccessibilityLabel("Показать поле ввода")
        inputStrip.onHover = { [weak self] in
            guard let self = self, self.folded, self.isVisible else { return }
            self.revealInput()
        }
        for v in [menuButton, field, transcript, compactStatus, liveButton, audioButton, speechButton, actionButton, wave, activity, completion, inputStrip] as [NSView] {
            glass.addSubview(v)
        }
        let options: NSTrackingArea.Options = [.activeAlways, .inVisibleRect, .mouseEnteredAndExited]
        inputStrip.addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: inputStrip, userInfo: nil))
        glass.addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil))
        render()
    }

    override func mouseEntered(with event: NSEvent) {
        foldTimer?.invalidate()
    }

    override func mouseExited(with event: NSEvent) {
        scheduleFold()
    }

    override func resignKey() {
        super.resignKey()
        scheduleFold()
    }

    override func orderOut(_ sender: Any?) {
        foldTimer?.invalidate()
        super.orderOut(sender)
    }

    @objc private func stripPressed() {
        revealInput()
        if !busy && !listening { focusInput() }
    }

    private func scheduleFold(delay: Double = 0.32) {
        foldTimer?.invalidate()
        guard hoverInput, !folded, isVisible else { return }
        foldTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self = self, self.isVisible, !self.frame.contains(NSEvent.mouseLocation) else { return }
            if NSEvent.pressedMouseButtons != 0 { self.scheduleFold(); return }
            self.foldInput()
        }
    }

    func foldInput() {
        guard hoverInput, !folded, isVisible,
              listening || (!isKeyWindow && field.stringValue.isEmpty) else { return }
        inputFrame = frame
        folded = true
        render()
    }

    func revealInput() {
        foldTimer?.invalidate()
        guard folded else { return }
        folded = false
        setFrame(inputFrame, display: false)
        render()
        scheduleFold()
    }

    private func layoutInput() {
        inputStrip.isHidden = !folded
        let showProgress = busy && !status.isEmpty && status != "✓"
        compactStatus.isHidden = !folded || (!preparingVoice && !waitingForVoice && !showProgress)
        if folded {
            // The mic, audio and LIVE buttons stay available independently
            // of the hover target. Dictated text lives in its own overlay.
            let controls = [showCompactMic ? speechButton : nil, busy ? actionButton : nil,
                            playback != .off ? audioButton : nil, live != .off ? liveButton : nil].compactMap { $0 }
            let active = !controls.isEmpty || status == "✓"
            let height: CGFloat = active ? 32 : 16
            let stripWidth: CGFloat = active ? 50 : 64
            var x = stripWidth
            if busy && !listening {
                activity.setFrameOrigin(NSPoint(x: x, y: 8))
                x += 20
            }
            if !compactStatus.isHidden {
                compactStatus.stringValue = preparingVoice ? "Включаю…" : (showProgress ? status : wakeHint)
                compactStatus.sizeToFit()
                let reserved = controls.reduce(x + 7) { $0 + $1.frame.width + 2 }
                if compactStatus.frame.width + reserved > Self.inputSize.width {
                    if waitingForVoice && !showProgress {
                        compactStatus.stringValue = wakePhrase
                        compactStatus.sizeToFit()
                    }
                    compactStatus.frame.size.width = min(compactStatus.frame.width, Self.inputSize.width - reserved)
                }
                compactStatus.setFrameOrigin(NSPoint(x: x, y: ((height - compactStatus.frame.height) / 2).rounded()))
                x += compactStatus.frame.width + 4
            }
            if status == "✓" && compactStatus.isHidden {
                completion.setFrameOrigin(NSPoint(x: x, y: 8))
                x += 20
            }
            for button in controls {
                button.setFrameOrigin(NSPoint(x: x, y: (height - button.frame.height) / 2))
                x += button.frame.width + 2
            }
            let width = x + (active ? 3 : 0)
            let compact = NSRect(x: (inputFrame.midX - width / 2).rounded(), y: inputFrame.maxY - height,
                                 width: width, height: height)
            if frame != compact { setFrame(compact, display: false) }
            inputStrip.frame = NSRect(x: 0, y: 0, width: stripWidth, height: height)
        } else {
            let w = Self.inputSize.width
            speechButton.setFrameOrigin(NSPoint(x: w - 66, y: 9))
            actionButton.setFrameOrigin(NSPoint(x: w - 36, y: 9))
            liveButton.setFrameOrigin(NSPoint(x: w - 126, y: 12))
            audioButton.setFrameOrigin(NSPoint(x: w - 157, y: 9))
            activity.setFrameOrigin(NSPoint(x: 13, y: 15))
        }
        (contentView as? Glass)?.pill(compact: folded)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && event.modifierFlags.contains(.command) && !event.modifierFlags.contains(.control) {
            switch event.keyCode {
            case 2: onVoice(); return // D on both Russian and Latin layouts
            case 13: onDismiss(); return
            case 43: onMenu(menuButton); return
            default: break
            }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let editor = field.currentEditor() else { return super.performKeyEquivalent(with: event) }
        switch event.keyCode {
        case 0: editor.selectAll(nil)
        case 7: editor.cut(nil)
        case 8: editor.copy(nil)
        case 9: editor.paste(nil)
        case 6: editor.undoManager?.undo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    func controlTextDidChange(_ obj: Notification) { render() }
    func controlTextDidBeginEditing(_ obj: Notification) { revealInput(); onEdit() }

    @objc private func menuPressed() { onMenu(menuButton) }
    @objc private func endLive() { onEndLive() }
    @objc private func endAudio() { onEndAudio() }
    @objc private func voicePressed() { onVoice() }
    @objc private func actionPressed() {
        if busy || listening { onStop() }
        else if !field.stringValue.isEmpty { submit() }
        else { onDismiss() }
    }
    @objc private func submit() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        field.stringValue = ""
        releaseFocus()
        onSubmit(text)
        render()
    }

    func focusInput() {
        revealInput()
        guard !listening else { return }
        makeKeyAndOrderFront(nil)
        makeFirstResponder(field)
    }

    func releaseFocus() {
        makeFirstResponder(nil)
        if isKeyWindow { resignKey() }
        scheduleFold()
    }

    func setTranscript(_ text: String) {
        spokenText = text
        updateTranscript()
    }

    private func updateTranscript() {
        if waitingForVoice {
            transcript.stringValue = wakeHint
            return
        }
        let listeningStatus = busy && !status.isEmpty ? status : "Слушаю…"
        transcript.stringValue = dictating ? "Диктовка" : (spokenText.isEmpty ? listeningStatus : spokenText)
    }
    func setLevel(_ level: CGFloat) { wave.add(level) }

    private func render() {
        if folded && !listening && !field.stringValue.isEmpty {
            revealInput()
            return
        }
        layoutInput()
        if listening { updateTranscript() }
        let streaming = live != .off
        liveButton.isHidden = !streaming
        if streaming {
            liveButton.layer?.backgroundColor = (live == .starting ? NSColor.systemOrange : NSColor.systemRed).cgColor
            liveButton.attributedTitle = NSAttributedString(string: live == .starting ? "  …" : " LIVE", attributes: [
                .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 10, weight: .bold)
            ])
            let tip = live == .starting ? "Подключение экрана. Отменить" : "Экран транслируется. Остановить трансляцию и задачу"
            liveButton.toolTip = tip
            liveButton.setAccessibilityLabel(tip)
        }
        let sound = playback != .off
        audioButton.isHidden = !sound
        if sound {
            audioButton.contentTintColor = playback == .starting ? .systemOrange : Paint.blue
            let tip = playback == .starting ? "Подключение звука компьютера. Отменить" :
                (takingNotes ? "Слушаю и веду заметки. Нажмите, чтобы выключить" : "Слушаю звук компьютера. Нажмите, чтобы выключить")
            audioButton.toolTip = tip
            audioButton.setAccessibilityLabel(tip)
        }
        let width = Self.inputSize.width - (sound ? 200 : (streaming ? 170 : 110))
        field.frame.size.width = width
        transcript.font = waitingForVoice ? .systemFont(ofSize: 12, weight: .medium) : field.font
        transcript.frame.origin.x = waitingForVoice ? 14 : field.frame.minX
        transcript.frame.size.width = waitingForVoice ? width + 26 : width
        let empty = field.stringValue.isEmpty
        let base = scopeTitle.isEmpty ? (guide ? "Что показать на экране?" : "Управлять компьютером") : scopeTitle
        let placeholder = preparingVoice ? "Включаю микрофон…" :
            (!status.isEmpty ? status : busy ? "" : (sound ? (takingNotes ? "Веду заметки" : "Экран и звук") : base))
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: Paint.ink.withAlphaComponent(0.68), .font: NSFont.systemFont(ofSize: 14.5, weight: .medium)
        ])
        menuButton.image = symbol(desktop ? "display.2" : (!scopeTitle.isEmpty ? "macwindow" : (guide ? "scope" : "cursorarrow.rays")), 15)
        menuButton.toolTip = scopeTitle.isEmpty ? "Режим и настройки" : "Область обзора · " + scopeTitle
        menuButton.setAccessibilityLabel(menuButton.toolTip)
        menuButton.contentTintColor = Paint.blue
        completion.isHidden = !folded || status != "✓" || !compactStatus.isHidden
        menuButton.isHidden = folded || busy || (listening && !dictating)
        wave.isHidden = folded || !listening || dictating || waitingForVoice
        field.isHidden = folded || listening
        transcript.isHidden = folded || !listening
        speechButton.isHidden = folded && !showCompactMic
        actionButton.isHidden = folded && !busy
        if busy && !listening { activity.startAnimation(nil) } else { activity.stopAnimation(nil) }
        speechButton.image = symbol(listening ? "mic.fill" : (preparingVoice ? "mic" : "mic.slash"), 16)
        if waitingForVoice {
            speechButton.toolTip = "Микрофон включён и ждёт фразу «Включи микрофон». Нажмите для полного отключения."
        } else if preparingVoice {
            speechButton.toolTip = "Отменить включение микрофона"
        } else {
            speechButton.toolTip = dictating ? "Остановить диктовку" : (listening ? "Выключить микрофон  ⌘D" : "Включить микрофон  ⌘D")
        }
        speechButton.setAccessibilityLabel(speechButton.toolTip)
        speechButton.contentTintColor = preparingVoice || waitingForVoice ? .systemOrange :
            (dictating || (folded && listening) ? .systemRed : (listening ? Paint.blue : Paint.ink))
        let stop = busy || listening
        actionButton.image = symbol(stop ? "stop.circle.fill" : (empty ? "xmark" : "arrow.up.circle.fill"),
                                    stop || !empty ? 21 : 11, .semibold)
        actionButton.contentTintColor = stop ? .systemRed : (empty ? .secondaryLabelColor : Paint.blue)
        actionButton.toolTip = stop ? "Остановить  Esc Esc" : (empty ? "Скрыть панель" : "Отправить  ↩")
        actionButton.setAccessibilityLabel(actionButton.toolTip)
        contentView?.layer?.borderColor = Paint.blue.withAlphaComponent(folded ? 0.48 : (busy || listening ? 1 : 0.63)).cgColor
    }

    func show(on screen: NSScreen? = nil, focus: Bool = false) {
        guard let screen = screen ?? screenForPointer() else { return }
        let startFolded = hoverInput && !focus && (!isVisible || folded)
        revealInput()
        let visible = screen.visibleFrame
        let x: CGFloat
        switch position {
        case "left": x = visible.minX + 16
        case "right": x = visible.maxX - frame.width - 16
        default: x = visible.midX - frame.width / 2
        }
        setFrameTopLeftPoint(NSPoint(x: x.rounded(), y: visible.maxY - inset))
        orderFrontRegardless()
        if startFolded { foldInput() }
        placeFeedback()
        if focus { focusInput() } else { scheduleFold(delay: 0.65) }
    }

    func snap(on screen: NSScreen) {
        let ratio = (frame.midX - screen.visibleFrame.minX) / screen.visibleFrame.width
        position = ratio < 0.33 ? "left" : ratio > 0.67 ? "right" : "center"
        show(on: screen)
        didSnap(position)
    }

    func screenForPointer() -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    func placeFeedback() {
        let frame = anchorFrame
        let visible = screen?.visibleFrame ?? frame
        var top = frame.minY - 8
        strip?.place(captionPlacement.anchor, avoiding: frame)
        for card in [captionCard as FloatingPanel?, feedback].compactMap({ $0 }) {
            if card === feedback {
                let area = replyPlacement.position == .panel ? visible : replyPlacement.anchor.screen
                let room = replyPlacement.position == .panel ? top - area.minY - 12 : area.height - 32
                feedback?.fit(in: NSSize(width: area.width - 32, height: room))
            }
            if card === feedback && replyPlacement.position != .panel {
                replyPlacement.watch()
                var target = replyPlacement.anchor.frame(for: card.frame.size, avoiding: frame)
                for other in [strip as FloatingPanel?, captionCard].compactMap({ $0 }) where other.isVisible && target.intersects(other.frame) {
                    let above = other.frame.maxY + 8
                    target.origin.y = above + target.height < replyPlacement.anchor.screen.maxY - 8 ?
                        above : other.frame.minY - 8 - target.height
                }
                card.setFrameOrigin(target.origin)
                continue
            }
            let x = min(max(visible.minX + 8, frame.midX - card.frame.width / 2), visible.maxX - card.frame.width - 8)
            card.setFrameTopLeftPoint(NSPoint(x: x, y: top))
            top = card.frame.minY - 8
        }
    }

    func showCaptions(_ transcript: PlaybackTranscript, source: CaptionSource = .media, expanded: Bool? = nil) {
        guard isVisible, (source == .microphone) == dictating,
              dictating || (live == .running && playback == .listening) else { return }
        let floating = captionPlacement.position != .panel
        if floating {
            if strip == nil {
                let display = SubtitleStrip()
                display.onHide = { [weak self] in self?.onHideCaptions() }
                display.onDrag = { [weak self] rect in self?.captionPlacement.move(to: rect) }
                strip = display
            }
            captionPlacement.watch()
            strip?.update(transcript, source: source, placement: captionPlacement.anchor, avoiding: anchorFrame)
            if expanded != true && (expanded == false || captionCard?.expanded != true) {
                captionCard?.orderOut(nil)
                captionCard = nil
                if feedback != nil { placeFeedback() }
                return
            }
        } else {
            strip?.orderOut(nil)
            strip = nil
        }
        if captionCard == nil {
            let card = CaptionCard()
            card.onHide = { [weak self] in
                if self?.strip != nil {
                    self?.captionCard?.orderOut(nil)
                    self?.captionCard = nil
                    self?.placeFeedback()
                } else { self?.onHideCaptions() }
            }
            card.onResize = { [weak self] in self?.placeFeedback() }
            captionCard = card
            placeFeedback()
        }
        guard let card = captionCard else { return }
        card.update(transcript, source: source)
        if let expanded = expanded {
            card.setExpanded(expanded)
            card.followLatest()
        }
        if !card.isVisible { card.orderFrontRegardless() }
    }

    func clearCaptions() {
        videoPlacement.pause()
        microphonePlacement.pause()
        strip?.orderOut(nil)
        strip = nil
        captionCard?.orderOut(nil)
        captionCard = nil
        placeFeedback()
    }

    func display(_ message: String, kind: ReplyContent = .plain, streaming: Bool = false) {
        if case .answer(let id) = kind, dismissedAnswer == id { return }
        guard !message.isEmpty else { clearMessage(); return }
        guard isVisible else { return }
        if feedback == nil {
            let card = ReplyCard()
            card.theme = replyTheme
            card.onClose = { [weak self] in
                guard let self = self, let content = self.feedback?.kind else { return }
                self.clearMessage()
                if case .answer(let id) = content { self.dismissedAnswer = id }
            }
            card.onResize = { [weak self] in self?.placeFeedback() }
            feedback = card
        }
        feedback?.update(message, kind: kind, streaming: streaming)
        placeFeedback()
        if feedback?.isVisible != true { feedback?.orderFrontRegardless() }
    }

    @objc func clearMessage() {
        dismissedAnswer = nil
        replyPlacement.pause()
        feedback?.orderOut(nil)
        feedback = nil
    }
}
