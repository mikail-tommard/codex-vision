import AppKit

final class Controller: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let session = Session()
    private let voice = Voice()
    private let computerAudio = ComputerAudio()
    private let translator = LiveTranslation()
    private let videoLabels = VideoLabels()
    private let videoPicker = VideoPicker()
    private var videoApplication: NSRunningApplication?
    private var translateVideoText = false
    private let notes = MediaNotes()
    private let factCheck = MediaTask()
    private var lastClaim: PlaybackTranscript?
    private var checking = false
    private var translation: VideoTranslation?
    private var dictation: DictationTranscript?
    private var dictationExpiry: Timer?
    private var playbackLanguage = "ru-RU"
    private var playbackUpdate: Timer?
    // Permission to hear applications is not a request to show or translate them.
    private var captionsEnabled = false
    private var captionRevision: UInt64 = 0
    private var deferredCaptions: CaptionRequest?
    private let shortcuts = Shortcuts()
    private let overlay = Overlay()
    private let panel = VisionPanel()
    private let settings = UserDefaults.standard
    private var tray: NSStatusItem!
    private var usage = [UsageWindow]()
    private var permissionCheck: Timer?
    private var preferences: String { settings.string(forKey: "personalInstructions") ?? "" }
    private var reply = ReplyStream()
    private var replyTimer: Timer?
    private var connected = false
    private var cancelling = false
    private enum Edit { case typing, speech }
    private var edit: Edit?
    private var holding: Bool { edit != nil }
    private var manual = false
    private var takeoverApp: NSRunningApplication?
    private var recap: Timer?
    private var safetyStop: Timer?
    private var previewTimer: Timer?
    private var draftIntent: CommandIntent?
    private var previewID: UInt64 = 0
    private var visiblePreview = false
    private var reposition: Timer?
    private var customMessage: String?
    private var guide = true
    private var speed = "fast"
    private var quick = true
    private var feed = false
    private var offline: String?
    private var models = [String: Bool]()
    private var model = ""
    private var priority = false
    // Sharing scope belongs to the current panel session, never to the model.
    private var scope = ""
    private var listing: ScreenRequest?
    private var questionAfterPick: String?
    private var waitingForLive: String?
    private var sharedDisplays = [NSNumber: NSRect]()

    private var displays: [NSNumber: NSRect] {
        var frames = [NSNumber: NSRect]()
        for screen in NSScreen.screens {
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                frames[id] = screen.frame
            }
        }
        return frames
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        tray = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        tray.button?.image = symbol("cursorarrow.rays", 15, .semibold)
        tray.button?.toolTip = "Codex Vision"
        let menu = NSMenu()
        menu.delegate = self
        tray.menu = menu
        panel.delegate = self
        panel.onDismiss = { [weak self] in self?.hide() }
        panel.onSubmit = { [weak self] in self?.submit($0) }
        panel.onVoice = { [weak self] in self?.toggleVoice() }
        panel.onEdit = { [weak self] in self?.holdForEdit() }
        panel.onStop = { [weak self] in
            if self?.voice.dictating == true { self?.voice.stop() } else { self?.stop() }
        }
        panel.onEndLive = { [weak self] in self?.endLive() }
        panel.onEndAudio = { [weak self] in self?.stopPlayback() }
        panel.onHideCaptions = { [weak self] in
            if self?.voice.dictating == true { self?.voice.stop() } else { self?.setCaptions(.hide) }
        }
        panel.onMenu = { [weak self] view in self?.showMenu(below: view) }
        panel.didSnap = { [weak self] in self?.settings.set($0, forKey: "position") }
        panel.position = settings.string(forKey: "position") ?? "center"
        panel.hoverInput = !settings.bool(forKey: "pinInput")
        speed = settings.string(forKey: "speed") ?? "rapid"
        voice.rapid = speed == "rapid"
        voice.liveActive = { [weak self] in self?.panel.live == .running }
        quick = !settings.bool(forKey: "disableQuick")
        feed = settings.bool(forKey: "feed")
        voice.language = settings.string(forKey: "language") ?? "ru-RU"
        voice.allowAppleService = settings.bool(forKey: "appleSpeech")
        if settings.string(forKey: "playbackLanguage") != "ru-RU", OfflineSpeech.available("en-US") {
            playbackLanguage = "en-US"
        }
        notes.onNotice = { [weak self] message, problem in
            guard let self = self else { return }
            self.panel.takingNotes = self.notes.recording
            if problem || (!self.panel.busy && !self.checking) { self.panel.display(message, kind: problem ? .warning : .plain) }
        }
        computerAudio.onState = { [weak self] state in self?.playbackChanged(state) }
        videoLabels.onScan = { [weak self] crop, id, revision in
            guard let self, self.panel.live == .running, self.scope == "desktop", self.panel.isVisible,
                  self.panel.playback == .listening, self.translateVideoText, self.captionsEnabled,
                  self.translation == .toRussian, self.dictation == nil else { return false }
            return self.session.scanVideo(crop, id: id, after: revision)
        }
        videoLabels.onCancel = { [weak self] in self?.session.stopVideoText() }
        videoLabels.onNeeded = { [weak self] labels in
            self?.translator.setLabels(labels)
            if !labels.isEmpty { self?.renderCaptions() }
        }
        videoLabels.onMissing = { [weak self] in
            self?.warning("Перевожу речь. Для надписей скажите «Выбери область видео» и обведите плеер мышью.")
        }
        videoLabels.onUnavailable = { [weak self] in
            self?.warning("Перевожу речь. Не удалось прочитать кадр для надписей. Проверьте область видео и лимиты чтения в конфиге.")
        }
        videoPicker.onFinish = { [weak self] rect in
            guard let self else { return }
            if let rect {
                self.panel.clearMessage()
                self.setVideoArea(rect)
            } else if self.translateVideoText { self.renderCaptions() }
        }
        translator.onLabel = { [weak self] original, text in self?.videoLabels.accept(original, text) }
        translator.onChange = { [weak self] in self?.renderCaptions() }
        translator.onFailure = { [weak self] in
            self?.setVideoText(false)
            self?.translation = nil
            self?.renderCaptions()
            self?.warning("Перевод недоступен. Показываю оригинал на языке видео.")
        }
        computerAudio.onChange = { [weak self] in
            guard let self = self else { return }
            if self.notes.recording, let transcript = self.computerAudio.current { self.notes.receive(transcript) }
            self.lastClaim?.expire(now: ProcessInfo.processInfo.systemUptime)
            if self.dictation == nil { self.renderCaptions() }
            self.schedulePlaybackUpdate()
        }
        computerAudio.onProblem = { [weak self] text in
            self?.stopPlayback()
            self?.warning(text)
        }
        voice.onText = { [weak self] phrase in
            // Partial speech can disappear on mute or recognition correction.
            // Only interrupt early when there is actual Mac input to suspend.
            if phrase.isEmpty { self?.abandonSpeechEdit() }
            else if self?.guide == false { self?.holdForEdit(.speech) }
            self?.panel.setTranscript(phrase)
            self?.previewSpeech(phrase)
        }
        voice.onLevel = { [weak self] in self?.panel.setLevel($0) }
        voice.onDictation = { [weak self] update in
            guard let self = self, self.dictation != nil else { return }
            if let position = self.dictation?.receive(update.text, complete: update.complete,
                                                       now: ProcessInfo.processInfo.systemUptime) {
                self.panel.microphonePlacement.choose(position)
                self.panel.clearCaptions()
            }
            self.renderCaptions()
        }
        voice.onDictationEnd = { [weak self] in
            self?.dictationExpiry?.invalidate()
            self?.dictationExpiry = nil
            self?.dictation = nil
            self?.panel.dictating = false
            self?.renderCaptions()
        }
        voice.onPreparing = { [weak self] in
            guard let self = self else { return }
            self.cancelPreview()
            self.panel.listening = false
            self.panel.waitingForVoice = false
            self.panel.preparingVoice = true
        }
        voice.onPhrase = { [weak self] text in
            self?.panel.setTranscript("")
            // Vosk hears «веди» as «введи» in this short audio command.
            if self?.panel.playback == .listening && text.lowercased() == "введи конспект" {
                self?.submit("Веди конспект")
            } else { self?.submit(text, spoken: true) }
        }
        voice.onListening = { [weak self] listening in
            self?.panel.preparingVoice = false
            self?.panel.waitingForVoice = listening && self?.voice.activation == .waiting
            self?.panel.listening = listening
            self?.panel.setTranscript("")
            if !listening { self?.cancelPreview() }
            if let self, self.panel.waitingForVoice, self.edit == .speech, !self.cancelling {
                self.customMessage = "Уточнение не закончено. Задача остановлена."
                self.stop(manual: true, keepMicrophone: true)
            }
        }
        voice.onProblem = { [weak self] text in
            self?.abandonSpeechEdit(text)
            self?.warning(text)
        }
        voice.onStop = { [weak self] in self?.stop() }
        shortcuts.helperPID = { [weak self] in self?.session.pid }
        shortcuts.toggle = { [weak self] in self?.toggle() }
        shortcuts.edit = { [weak self] in
            guard let self = self else { return }
            self.holdForEdit()
            self.voice.stop()
            self.present()
        }
        shortcuts.stop = { [weak self] in
            if self?.panel.isVisible == true { self?.stop() }
        }
        shortcuts.takeover = { [weak self] in
            guard let self else { return }
            self.takeoverApp = NSWorkspace.shared.frontmostApplication
            self.stop(manual: true, keepMicrophone: self.pauseVoiceCommands())
        }
        panel.replyTheme = ReplyTheme(settings: settings)
        overlay.obstacles = { [weak self] in
            guard let self else { return [] }
            let windows: [NSWindow?] = [self.panel, self.panel.feedback, self.panel.captionCard, self.panel.strip]
            return windows.compactMap { window in
                guard let window, window.isVisible else { return nil }
                return window.frame.insetBy(dx: -10, dy: -10)
            }
        }
        videoLabels.obstacles = overlay.obstacles
        let saved = settings.string(forKey: "panelShortcut").flatMap(PanelShortcut.init(stored:))
        let registered = shortcuts.configure(saved)
        shortcuts.install()
        session.receive = { [weak self] event in self?.handle(event) }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidSleepNotification] {
            workspace.addObserver(self, selector: #selector(suspend), name: name, object: nil)
        }
        workspace.addObserver(self, selector: #selector(appChanged),
                              name: NSWorkspace.didActivateApplicationNotification, object: nil)
        panel.show()
        if !registered {
            warning("Сочетание занято. Для вызова панели используйте Fn или выберите другое сочетание в меню.")
        } else if !settings.bool(forKey: "introducedWindows") {
            panel.display("Наведите курсор на синюю полоску или нажмите Fn, чтобы открыть поле ввода. Дважды нажмите Esc для остановки.\n\nСейчас включены подсказки. По запросу Codex может получить снимок активного окна. В меню слева можно выбрать другое окно или весь рабочий стол.")
            settings.set(true, forKey: "introducedWindows")
        }
        session.start(guide: true)
        voice.prepare()
    }

    func applicationWillTerminate(_ notification: Notification) {
        setVideoText(false)
        videoPicker.finish()
        cancelCheck()
        notes.closeLocally()
        computerAudio.stop()
        voice.stop()
        translator.stop()
        session.close()
        overlay.clear()
        overlay.follow(false)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        present()
        return true
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        overlay.clear()
        // Full-screen apps can change the menu bar and visibleFrame without
        // changing which displays were shared. Only stop for a new layout.
        if panel.live != .off && sharedDisplays != displays {
            endLive(silent: true)
            warning("Изменился состав экранов. Для продолжения включите трансляцию заново.")
        }
        if panel.isVisible { panel.show() }
    }

    func windowDidMove(_ notification: Notification) {
        panel.placeFeedback()
        guard NSEvent.pressedMouseButtons & 1 == 1, panel.isVisible, !panel.folded else { return }
        reposition?.invalidate()
        reposition = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] timer in
            guard let self = self, self.panel.isVisible else { timer.invalidate(); return }
            if NSEvent.pressedMouseButtons & 1 == 0 {
                timer.invalidate()
                if let screen = self.panel.screen { self.panel.snap(on: screen) }
            }
        }
    }

    @objc private func appChanged() { cancelPreview(); overlay.clear(); videoLabels.focusChanged() }
    @objc private func suspend() { hide() }

    private func toggle() {
        if panel.isVisible && !panel.folded { hide() }
        else { present() }
    }

    private func present() {
        panel.show(focus: !panel.busy || holding)
        if !session.connected { session.start(guide: guide) }
    }

    private func hide() {
        setVideoText(false)
        videoPicker.finish()
        panel.videoPlacement.pinVideo(nil)
        videoApplication = nil
        reposition?.invalidate()
        permissionCheck?.invalidate()
        stop()
        session.close()
        connected = false
        finishTask()
        panel.field.stringValue = ""
        panel.clearMessage()
        panel.orderOut(nil)
        resetReply()
        listing = nil
        questionAfterPick = nil
        setScope("")
    }

    private func cancelPreview() {
        previewTimer?.invalidate()
        draftIntent = nil
        previewID &+= 1
        if visiblePreview { overlay.clearTemporary(); visiblePreview = false }
    }

    private func previewSpeech(_ phrase: String) {
        cancelPreview()
        guard quick, voice.listening, !voice.dictating, !phrase.isEmpty, phrase.utf8.count <= 1024,
              MicrophoneCommand.parse(phrase) == nil else { return }
        // Prepare routing even with LIVE running or while correcting a task.
        // This does not start a turn, capture an image or change any settings.
        draftIntent = CommandIntent(phrase, listening: panel.playback == .listening, spoken: true)
        guard (scope.isEmpty || scope == "desktop"), !panel.busy else { return }
        let id = previewID
        previewTimer = Timer.scheduledTimer(withTimeInterval: voice.rapid ? 0.04 : 0.10, repeats: false) { [weak self] _ in
            guard let self = self, self.previewID == id, self.voice.listening,
                  self.quick, !self.panel.busy else { return }
            self.session.preview(phrase, id: id, scope: self.scope,
                                 windows: self.draftIntent?.preparesWindowList == true)
        }
    }

    private let wakeSetting = "localVoiceWake"
    private let wakeNotice = """
        С голосовым включением после «Выключи микрофон» или 55 секунд тишины микрофон остаётся включённым. Оранжевый значок означает, что панель ждёт «Включи микрофон» до конца LIVE, без LIVE — до 5 минут.

        В ожидании речь распознаётся только на Mac. Запустить команды голосом может любой человек рядом. Для полного отключения нажмите микрофон или скажите «Выключи микрофон полностью».

        Выбор запомнится для ручных включений. При запуске приложения микрофон выключен.
        """

    private func microphoneMode() -> Bool? {
        guard voice.supportsActivation else { return false }
        if let saved = settings.object(forKey: wakeSetting) as? Bool { return saved }
        let alert = NSAlert()
        alert.messageText = "Как возобновлять команды после паузы?"
        alert.informativeText = wakeNotice
        alert.addButton(withTitle: "Только вручную")
        alert.addButton(withTitle: "Включать голосом")
        alert.addButton(withTitle: "Отмена")
        let selection = alert.runModal()
        guard selection == .alertFirstButtonReturn || selection == .alertSecondButtonReturn else { return nil }
        let enabled = selection == .alertSecondButtonReturn
        settings.set(enabled, forKey: wakeSetting)
        return enabled
    }

    private func toggleVoice() {
        // A microphone click is not a request to edit the text field. Making
        // the panel key on mute can hide the real target from Accessibility.
        panel.releaseFocus()
        if voice.requested {
            voice.stop()
            abandonSpeechEdit()
        } else {
            guard let useWake = microphoneMode(), panel.isVisible, !voice.requested else {
                abandonSpeechEdit()
                return
            }
            panel.clearMessage()
            if !session.connected { session.start(guide: guide) }
            if useWake { voice.startVoiceActivation(waiting: false) }
            else { voice.start() }
        }
    }

    private func handleMicrophone(_ command: MicrophoneCommand) {
        // A typed wake command must also leave standby. In standby the
        // microphone is open, but ordinary commands are still blocked.
        if command == .enable && voice.activation == .waiting {
            voice.startVoiceActivation(waiting: false)
            return
        }
        let enabled = command.enabled(requested: voice.requested)
        if !enabled && command != .fullStop && voice.pauseForActivation() {
            if holding {
                customMessage = "Задача остановлена. Микрофон ждёт фразу «Включи микрофон»."
                stop(manual: true, keepMicrophone: true)
            }
            return
        }
        if holding {
            // A completed voice command is not another pending clarification.
            // Close the interrupted task without reissuing any Mac input.
            if !enabled || (edit == .speech && voice.requested) {
                customMessage = enabled ? "Микрофон включён. Прерванная задача остановлена."
                                        : "Микрофон выключен. Прерванная задача остановлена."
                stop(manual: true, keepMicrophone: enabled)
                return
            }
            // A typed activation during an edit switches to spoken input.
            edit = .speech
        }
        if enabled != voice.requested { toggleVoice() }
        else if !panel.busy && !panel.preparingVoice {
            panel.display(enabled ? "Микрофон уже включён." : "Микрофон уже выключен.")
        }
    }

    private func toggleVoiceActivation() {
        if settings.bool(forKey: wakeSetting) {
            settings.set(false, forKey: wakeSetting)
            if voice.activation != .disabled { voice.stop() }
            abandonSpeechEdit()
            return
        }
        guard !panel.busy, !voice.dictating, !panel.preparingVoice, voice.supportsActivation else { return }
        guard approve("Включить голосовое ожидание?", wakeNotice, action: "Включить ожидание") else { return }
        guard !panel.busy, !voice.dictating, !panel.preparingVoice else { return }
        settings.set(true, forKey: wakeSetting)
        if !panel.isVisible { panel.show() }
        panel.releaseFocus()
        voice.startVoiceActivation()
    }

    private func abandonSpeechEdit(_ message: String = "Уточнение не закончено. Я остановился. Проверьте окно и повторите команду.") {
        // Never resume an interrupted input action on a discarded fragment.
        guard edit == .speech, !cancelling else { return }
        customMessage = message
        stop(manual: true, keepMicrophone: pauseVoiceCommands())
    }

    private func pauseVoiceCommands() -> Bool {
        if voice.activation == .active { voice.pauseForActivation() }
        return voice.activation == .waiting && voice.requested
    }

    private func holdForEdit(_ source: Edit = .typing) {
        guard panel.busy, !cancelling else { return }
        if holding {
            if source == .typing { edit = .typing }
            return
        }
        invalidateCaptionRequest()
        resetReply()
        edit = source
        shortcuts.watching = false
        overlay.follow(false)
        session.hold()
        panel.status = "Уточните команду…"
    }

    private func submit(_ text: String, routed: Bool = false, resume: Bool = false, spoken: Bool = false) {
        permissionCheck?.invalidate()
        let draft = spoken ? draftIntent : nil
        let prepared = spoken && quick && !panel.busy && draft?.matches(text, listening: panel.playback == .listening) == true
            ? previewID : 0
        cancelPreview()
        if cancelling && MicrophoneCommand.parse(text) == .fullStop {
            voice.stop()
            return
        }
        guard !cancelling else { warning("Остановка ещё выполняется. Дождитесь её завершения."); return }
        guard text.utf8.count <= 32768 else { warning("Слишком длинная команда. Сократите текст."); return }
        if Voice.isStop(text) { stop(); return }
        if let command = MicrophoneCommand.parse(text) {
            handleMicrophone(command)
            return
        }
        if !panel.busy, let edit = HintChange.parse(text), let index = overlay.marks.indices.last {
            overlay.change(at: index, edit)
            return
        }
        if let change = ReplyTheme.Change.parse(text) {
            if holding { stop(manual: true) }
            setTheme(change)
            return
        }
        if panel.live == .starting || panel.playback == .starting {
            waitingForLive = text
            return
        }
        invalidateCaptionRequest()
        let listening = panel.playback == .listening
        let intent = draft?.finalized(text, listening: listening) ?? CommandIntent(text, listening: listening, spoken: spoken)
        if let request = intent.media,
           request != .followupSources || lastClaim != nil {
            if holding {
                customMessage = ""
                stop(manual: true)
            }
            handleMedia(request)
            return
        }
        if let request = intent.captions {
            if holding {
                customMessage = ""
                stop(manual: true)
            }
            setCaptions(request)
            return
        }
        cancelCheck()
        lastClaim = nil
        if !guide, !panel.busy, !resume, !routed, listening, MediaRequest.isSpeechQuestion(text) {
            answerSpeechQuestion(text)
            return
        }
        if !routed && !panel.busy {
            let request = intent.screen
            switch request {
            case .desktop where scope != "desktop":
                guard enableDesktop() else { return }
            case .inventory, .editorStatus:
                requestWindows(request, preview: prepared, phrase: text)
                return
            case .editorView where scope.isEmpty:
                requestWindows(.editorView, question: text, preview: prepared, phrase: text)
                return
            default: break
            }
        }
        if ["убери последний рисунок", "удали последнюю метку", "remove last drawing"].contains(
            text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))) {
            if holding { stop(manual: true) }
            else { overlay.remove(at: overlay.marks.count - 1) }
            return
        }
        if ["убери рисунок", "очисти рисунки", "убери подсказки", "убери метки", "очисти подсказки", "clear hints", "clear annotations"].contains(
            text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))) {
            overlay.clear()
            panel.clearMessage()
            if holding { stop() }
            return
        }
        guard panel.busy || confirmUsage() else {
            if resume { return }
            panel.field.stringValue = text
            panel.focusInput()
            return
        }
        guard session.start(guide: guide) else { return }
        resetReply()
        customMessage = nil
        takeoverApp = nil
        manual = false
        recap?.invalidate()
        panel.clearMessage()
        overlay.clearTemporary()
        panel.releaseFocus()
        panel.busy = true
        edit = nil
        panel.status = ""
        shortcuts.watching = !guide
        session.submit(text, speed: speed, feed: feed, quick: quick, model: model, priority: priority,
                       scope: scope, live: panel.live == .running, audio: guide ? computerAudio.current : nil,
                       panel: captionState, preferences: preferences, resume: resume, preview: prepared)
    }

    private func stop(manual: Bool = false, keepMicrophone: Bool = false) {
        if panel.live != .off && !manual { endLive(); return }
        cancelPreview()
        if voice.requested && !keepMicrophone { voice.stop() }
        overlay.clear()
        overlay.follow(false)
        shortcuts.watching = false
        if !panel.busy {
            panel.clearMessage()
            return
        }
        guard !cancelling else { return }
        self.manual = manual
        cancelling = true
        resetReply()
        panel.status = "Останавливаю…"
        panel.clearMessage()
        safetyStop = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
            guard let self = self, self.cancelling else { return }
            if self.panel.live != .off { self.endLive(silent: true) }
            self.session.close()
            self.connected = false
            self.finishTask()
            self.panel.display("Соединение закрыто. Действия остановлены.")
        }
        session.stop(keepLive: manual && panel.live == .running, takeover: manual && takeoverApp != nil)
    }

    private func finishTask() {
        replyTimer?.invalidate()
        replyTimer = nil
        if !reply.complete { resetReply() }
        invalidateCaptionRequest()
        playbackUpdate?.invalidate()
        playbackUpdate = nil
        shortcuts.watching = false
        overlay.follow(false)
        safetyStop?.invalidate()
        cancelling = false
        edit = nil
        panel.busy = false
        panel.status = ""
        tray.button?.toolTip = panel.live == .off ? "Codex Vision" :
            (panel.playback == .listening ? "Codex Vision · LIVE · звук" : "Codex Vision · LIVE")
    }

    private func warning(_ text: String) {
        if !panel.isVisible { return }
        panel.display(text, kind: .warning)
    }

    private func resetReply() {
        replyTimer?.invalidate()
        replyTimer = nil
        if panel.feedback?.kind == .answer(reply.id) { panel.clearMessage() }
        reply = ReplyStream()
    }

    private func showAnswer() {
        guard !cancelling, !holding else { return }
        let body = reply.visible
        guard !body.isEmpty else {
            if panel.feedback?.kind == .answer(reply.id) { panel.clearMessage() }
            return
        }
        let first = panel.feedback?.kind != .answer(reply.id)
        panel.display(body, kind: .answer(reply.id), streaming: !reply.complete)
        if first || reply.complete { overlay.avoidPanels() }
    }

    private func receiveReply(_ e: Event) {
        guard panel.busy, !holding, !cancelling else { return }
        let previous = reply.id
        guard reply.receive(e) else { return }
        if previous != reply.id || reply.complete {
            replyTimer?.invalidate()
            replyTimer = nil
            if previous != reply.id && panel.feedback?.kind == .answer(previous) { panel.clearMessage() }
            showAnswer()
            return
        }
        // Paint the first chunk immediately, then coalesce layout and
        // Markdown work without delaying the authoritative final message.
        if replyTimer == nil {
            replyTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { [weak self] _ in
                self?.replyTimer = nil
                self?.showAnswer()
            }
        }
    }

    private func handle(_ e: Event) {
        if e.type == "video_text" {
            if let id = e.scan_id { videoLabels.receive(id: id, revision: e.revision ?? 0, lines: e.labels) }
            return
        }
        if cancelling && !["done","stopped","fatal","error","warning","unresponsive"].contains(e.type) { return }
        switch e.type {
        case "live_ready":
            guard panel.live == .starting, panel.isVisible else { endLive(silent: true); return }
            panel.live = .running
            voice.enteredLive()
            panel.status = ""
            if panel.playback == .starting {
                startPlayback()
            } else {
                if panel.playback == .listening {
                    // A change of input policy replaces only the screen helper.
                    tray.button?.toolTip = "Codex Vision · LIVE · звук"
                    voice.finishPlaybackConsent()
                    renderCaptions()
                }
                resumeWaitingCommand()
            }
        case "live_stopped": endLive()
        case "windows":
            handleWindows(e.windows ?? [])
        case "preview":
            guard e.preview_id == previewID, quick, voice.listening, !panel.busy else { return }
            overlay.show(e.marks ?? [], dismissible: false)
            visiblePreview = true
        case "usage":
            usage = e.windows_usage ?? []
        case "local_ready":
            usage = []
            shortcuts.approving = e.confirm ?? true
        case "offline":
            connected = false
            offline = e.text
            models.removeAll()
        case "refreshing":
            connected = false
            if panel.busy && !holding { panel.status = "Подключаюсь…" }
        case "ready":
            connected = true
            if panel.busy && !holding { panel.status = "" }
            session.readUsage()
            offline = nil
            models = e.models ?? [:]
            if models[model] == nil {
                model = e.model ?? ""
                priority = false
            }
            shortcuts.approving = e.confirm ?? true
        case "working", "steering":
            if !holding { panel.status = "" }
        case "waiting":
            guard panel.busy, !holding, let status = e.waitStatus else { return }
            panel.status = status
        case "frame":
            let progress = panel.live == .running ? "Кадр · \(e.count ?? 0)" :
                (feed ? "Автокадры · \(e.count ?? 0) из 12" : "Снимок · \(e.count ?? 0)")
            tray.button?.toolTip = "Codex Vision · \(progress)"
        case "tool":
            let name = e.name ?? ""
            let action = ["desktop_act","vision_sequence","mouse_drag","ui_fill_batch","local_point","local_click"].contains(name)
            if name == "window_focus" { overlay.clear() }
            else if action { overlay.clearTemporary() }
            overlay.follow(action)
        case "sequence_progress":
            guard panel.busy, !holding, let count = e.count, let total = e.total, count > 0, count <= total else { return }
            panel.status = "Проверено \(count) из \(total)"
            if count == total { overlay.follow(false) }
        case "tool_end":
            overlay.follow(false)
            if panel.status.hasPrefix("Проверено ") { panel.status = "" }
        case "marks": overlay.show(e.marks ?? [])
        case "caption_request":
            guard let id = e.id else { return }
            session.captionResult(id: id, result: handleCaptionRequest(e))
        case "answer", "answer_delta", "answer_clear":
            receiveReply(e)
        case "done":
            let wasCancelling = cancelling
            let queued = !cancelling && !holding ? deferredCaptions : nil
            finishTask()
            let completed = e.local_ms != nil || reply.text == "✓"
            if !wasCancelling && !completed {
                if reply.text.isEmpty && customMessage == nil && queued == nil {
                    warning("Codex завершил задачу без ответа. Проверьте результат перед новой командой.")
                } else { showAnswer() }
            }
            if let request = queued, panel.isVisible, !voice.dictating {
                let decision = captionState.decision(request, notes: notes.recording || notes.saving)
                if decision == .consent || decision == .switching { setCaptions(request) }
            }
            if completed && !wasCancelling && customMessage == nil {
                panel.status = "✓"
                recap = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
                    if self?.panel.status == "✓" { self?.panel.status = "" }
                }
            }
        case "stopped":
            finishTask()
            if manual, e.can_resume == true, customMessage == nil, !guide, let app = takeoverApp {
                panel.display("Управление у вас. Перед продолжением я проверю текущее окно.", kind: .interrupted)
                panel.feedback?.onResume = { [weak self] in
                    guard let self = self, !self.panel.busy, !self.guide, self.connected,
                          self.panel.feedback?.kind == .interrupted else { return }
                    guard !app.isTerminated, NSWorkspace.shared.frontmostApplication == app else {
                        self.warning("Активное приложение сменилось. Вернитесь в нужное окно и уточните задачу.")
                        return
                    }
                    guard self.panel.field.stringValue.isEmpty else { self.panel.focusInput(); return }
                    self.submit("Продолжи прерванную задачу. Сначала заново проверь текущее окно. Сохрани ручные изменения. Не повторяй выполненные или неподтверждённые действия. При сомнениях спроси. Это не подтверждение действий.", resume: true)
                }
            } else {
                panel.display(customMessage ?? (manual ? "Управление у вас. Я остановился." : "Остановлено."))
            }
            takeoverApp = nil
            manual = false
        case "warning":
            if !reply.complete { resetReply() }
            if listing != nil { listing = nil; questionAfterPick = nil; panel.status = "" }
            customMessage = e.text
            warning(e.text ?? "Проверьте команду.")
        case "fatal", "error", "unresponsive":
            if e.type == "fatal" {
                stopPlayback()
                endLive(silent: true)
                connected = false; listing = nil; questionAfterPick = nil; setScope("")
            }
            finishTask()
            if e.type == "fatal" {
                voice.stop()
            } else if voice.activation != .disabled {
                voice.pauseForActivation()
            } else if e.type == "error" {
                voice.stop()
            }
            overlay.clear()
            warning(e.text ?? "Не удалось выполнить задачу.")
        default: break
        }
    }

    private func showMenu(below view: NSView) {
        let menu = NSMenu()
        menu.delegate = self
        menu.popUp(positioning: nil, at: NSPoint(x: -4, y: -8), in: view)
    }

    private func setScope(_ id: String, name: String = "") {
        scope = id
        panel.desktop = id == "desktop"
        panel.scopeTitle = panel.desktop ? "Весь рабочий стол" : name
        overlay.clear()
        panel.clearMessage()
    }

    private func cancelCheck() {
        guard checking else { return }
        checking = false
        factCheck.cancel()
        if !panel.busy { panel.status = "" }
    }

    // The control thread never receives playback. A user asking about the
    // speaker gets a separate text-only answer with no desktop or web tools.
    private func answerSpeechQuestion(_ text: String) {
        guard let current = computerAudio.current, !current.lines.isEmpty else {
            warning("За последнюю минуту речь не распознана. Проверьте язык видео.")
            return
        }
        guard confirmUsage() else { return }
        panel.releaseFocus()
        panel.clearMessage()
        checking = true
        panel.status = "Разбираю речь из видео…"
        factCheck.run(.question, transcript: current, question: text) { [weak self] answer in
            guard let self, self.checking, self.panel.playback == .listening else { return }
            self.checking = false
            guard !self.panel.busy else { return }
            self.panel.status = ""
            if let answer { self.panel.display(answer) }
            else { self.warning("Не удалось получить ответ о речи из видео.") }
        }
    }

    private func handleMedia(_ request: MediaRequest) {
        if guide && !voice.dictating { voice.stop() }
        switch request {
        case .finishNotes:
            guard notes.recording else {
                panel.display(notes.saving ? "Сохраняю заметки…" : "Сейчас заметки не ведутся.")
                return
            }
            notes.finish()
            return
        case .showNotes:
            guard let url = notes.location else { panel.display("В этом сеансе заметок пока нет."); return }
            let summary = notes.preview.isEmpty ? "Готовых пунктов пока нет." : notes.preview
            panel.display(summary + "\nДокументы/Codex Vision/" + url.lastPathComponent)
            return
        case .startNotes where panel.playback == .off:
            enablePlayback(afterApproval: "Веди заметки")
            return
        default: break
        }
        guard let current = computerAudio.current else {
            warning("Сначала включите «Слышать звук компьютера» и дождитесь речи.")
            return
        }
        if request == .startNotes || request == .summarize {
            notes.begin(current, once: request == .summarize)
            return
        }
        // Freeze the claim now. New speech can neither steer the check nor
        // change its subject when the user asks for sources afterwards.
        var claim = request == .followupSources ? lastClaim : current.excerpt(Array(current.lines.suffix(4)))
        claim?.expire(now: ProcessInfo.processInfo.systemUptime)
        guard let fragment = claim, !fragment.lines.isEmpty else {
            warning("Не расслышал утверждение за последнюю минуту. Повторите фрагмент и проверьте язык видео.")
            return
        }
        cancelCheck()
        lastClaim = fragment
        panel.clearMessage()
        checking = true
        panel.status = request == .check ? "Проверяю утверждение…" : "Проверяю источники…"
        factCheck.run(request == .check ? .check : .sources, transcript: fragment) { [weak self] answer in
            guard let self = self, self.checking, self.panel.playback == .listening else { return }
            self.checking = false
            if !self.panel.busy { self.panel.status = "" }
            if let answer = answer { self.panel.display(answer, kind: .sources) }
            else { self.warning("Codex не смог проверить утверждение. Проверьте подключение и повторите вопрос.") }
        }
    }

    private func enablePlayback(show: Bool = false, translate pair: VideoTranslation? = nil,
                                videoText: Bool = false, afterApproval: String? = nil) {
        guard !panel.busy, listing == nil, panel.playback == .off, panel.live != .starting else { return }
        panel.show()
        let selected = pair?.source ?? playbackLanguage
        guard OfflineSpeech.available(selected) else {
            warning("Для звука компьютера нужна сборка с локальным распознаванием --offline-speech.")
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            warning("Разрешите Codex Vision запись экрана в меню «Доступ к экрану и управлению…».")
            return
        }
        let screens = panel.live == .off
            ? "Включится LIVE для всех мониторов. По запросу можно увидеть и перекрытое окно.\n\n" : ""
        let language = pair?.name ?? (selected == "ru-RU" ? "русский" : "английский")
        if selected == "en-US" { EnglishVideoModel.warm() }
        let policy = guide
            ? "В режиме подсказок Codex получает экран и речь за последнюю минуту с обновлениями."
            : "Управление Mac останется включённым. Вопросы о речи получают только расшифровку за последнюю минуту в отдельном диалоге без управления."
        let microphone = voice.requested && !voice.dictating && OfflineSpeech.available(voice.language)
            ? "Включённый микрофон продолжит работу. Через колонки речь из видео может попасть в команды." : "Микрофон не требуется."
        let display = videoText ? "Переведу речь и английские надписи в области видео на этом Mac." :
            (show ? "Покажу запрошенные субтитры." : "Текст и перевод появятся только по вашей команде.")
        voice.pauseForPlaybackConsent()
        defer { if panel.playback == .off { voice.finishPlaybackConsent() } }
        guard approve("Слышать звук компьютера?",
            screens + "Mac распознаёт речь приложений. Язык видео — \(language). \(display) \(microphone)\n\n\(policy) Для заметок и проверки фактов отправляется текст. Возможен поиск по публичным фактам. В речь могут попасть личные данные.\n\nКнопка динамика выключает звук, LIVE останавливает всё.",
            action: "Включить") else { return }
        guard panel.isVisible, !panel.busy, listing == nil else { return }
        panel.releaseFocus()
        panel.clearMessage()
        translation = pair
        playbackLanguage = selected
        if pair != nil { settings.set(selected, forKey: "playbackLanguage") }
        captionsEnabled = show
        setVideoText(videoText)
        waitingForLive = afterApproval
        panel.playback = .starting
        if panel.live == .running { startPlayback() }
        else { beginLive() }
    }

    private func startPlayback() {
        guard panel.live == .running, panel.isVisible else { stopPlayback(); return }
        recap?.invalidate()
        panel.status = "Подключаю звук…"
        computerAudio.start(language: playbackLanguage)
    }

    private func playbackChanged(_ state: ComputerAudio.State) {
        panel.playback = state
        voice.playbackEcho = computerAudio.echoReference
        switch state {
        case .starting: break
        case .listening:
            guard panel.live != .off, panel.isVisible else { stopPlayback(); return }
            guard panel.live == .running else { return }
            voice.finishPlaybackConsent()
            panel.status = ""
            tray.button?.toolTip = "Codex Vision · LIVE · звук"
            renderCaptions()
            resumeWaitingCommand()
        case .off:
            setVideoText(false)
            videoPicker.finish()
            panel.videoPlacement.pinVideo(nil)
            videoApplication = nil
            if panel.isVisible && panel.live == .running { voice.finishPlaybackConsent() }
            invalidateCaptionRequest()
            cancelCheck()
            lastClaim = nil
            notes.closeLocally()
            panel.takingNotes = false
            translator.stop()
            translation = nil
            captionsEnabled = false
            playbackUpdate?.invalidate()
            playbackUpdate = nil
            waitingForLive = nil
            if !panel.busy { panel.status = "" }
            session.stopAudio()
            if panel.live != .off { tray.button?.toolTip = "Codex Vision · LIVE" }
        }
    }

    private func resumeWaitingCommand() {
        if let text = waitingForLive {
            waitingForLive = nil
            submit(text)
        }
    }

    private func schedulePlaybackUpdate() {
        guard guide, panel.busy, !holding, !cancelling, playbackUpdate?.isValid != true else { return }
        playbackUpdate = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            guard let self = self, self.guide, self.panel.busy, !self.holding, !self.cancelling,
                  let latest = self.computerAudio.current else { return }
            self.session.updateAudio(latest)
        }
    }

    private func stopPlayback() {
        guard panel.playback != .off else { return }
        waitingForLive = nil
        // A preflight failure can precede the capture source's first state
        // transition. Clear the pending UI and microphone pause in both cases.
        if computerAudio.state == .off { playbackChanged(.off) }
        else { computerAudio.stop() }
        if !panel.busy { panel.status = ""; panel.clearMessage() }
    }

    private func beginDictation(_ position: CaptionPosition?) {
        guard !panel.busy || cancelling else { warning("Завершите задачу перед диктовкой."); return }
        guard OfflineSpeech.available(voice.language) else {
            voice.stop()
            warning("Для диктовки выберите русский или английский с локальной моделью.")
            return
        }
        if !panel.isVisible { panel.show() }
        panel.releaseFocus()
        panel.clearMessage()
        cancelPreview()
        videoLabels.stop()
        translator.stop()
        panel.dictating = true
        if let position = position { panel.microphonePlacement.choose(position) }
        dictation = DictationTranscript(language: voice.language)
        dictationExpiry?.invalidate()
        dictationExpiry = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self, let count = self.dictation?.text.lines.count else { return }
            self.dictation?.expire(now: ProcessInfo.processInfo.systemUptime)
            if self.dictation?.text.lines.count != count { self.renderCaptions() }
        }
        voice.startDictation()
        renderCaptions()
    }

    private func invalidateCaptionRequest() {
        captionRevision &+= 1
        deferredCaptions = nil
    }

    private var captionState: CaptionState {
        CaptionState(revision: captionRevision, listening: panel.playback == .listening,
                     visible: captionsEnabled, language: playbackLanguage, pair: translation,
                     position: panel.videoPlacement.position, english: OfflineSpeech.available("en-US"),
                     russian: OfflineSpeech.available("ru-RU"), toRussian: translator.available(.toRussian),
                     toEnglish: translator.available(.toEnglish), videoText: translateVideoText && dictation == nil)
    }

    private func handleCaptionRequest(_ event: Event) -> String {
        guard panel.isVisible, panel.busy, !cancelling, !holding, !voice.dictating,
              panel.playback != .starting, panel.live != .starting, event.revision == captionRevision,
              let mode = event.mode, let position = event.position,
              let request = CaptionRequest.fromPanelTool(mode: mode, placement: position, x: event.x, y: event.y)
        else { return "stale" }
        let decision = captionState.decision(request, notes: notes.recording || notes.saving)
        switch decision {
        case .apply:
            // LIVE and computer audio are already authorized. Only change
            // presentation. Do not send the video speech through submit().
            guard setCaptions(request) else { return "stale" }
            if case .translate(let pair) = request.action, translator.pair != pair { return "unavailable" }
            return "applied"
        case .consent, .switching:
            // The normal native consent dialog or a language change may
            // restart the session. Only proceed on a successful, current turn.
            invalidateCaptionRequest()
            deferredCaptions = request
        default: break
        }
        return decision.rawValue
    }

    private func setVideoText(_ enabled: Bool) {
        translateVideoText = enabled
        if !enabled {
            videoLabels.stop()
            translator.setLabels([])
        }
    }

    private func setVideoArea(_ rect: NSRect?) {
        invalidateCaptionRequest()
        videoLabels.stop()
        videoApplication = NSWorkspace.shared.frontmostApplication
        panel.videoPlacement.pinVideo(rect)
        if captionsEnabled { renderCaptions() }
    }

    @discardableResult
    private func setCaptions(_ request: CaptionRequest) -> Bool {
        invalidateCaptionRequest()
        let current = panel.strip?.frame ?? panel.captionCard?.frame
        switch request.action {
        case .selectVideo:
            guard !voice.dictating else { return false }
            videoLabels.stop()
            panel.releaseFocus()
            videoPicker.show()
            return true
        case .hideLabels:
            setVideoText(false)
            return true
        case .listen:
            cancelCheck()
            if notes.recording { notes.finish() }
            if voice.dictating { voice.stop() }
            if panel.playback == .off { enablePlayback() }
            else { setCaptions(.hide) }
            return true
        case .microphone:
            beginDictation(request.position)
            return true
        case .moveReply:
            if let position = request.position {
                panel.replyPlacement.choose(position)
                panel.placeFeedback()
            }
            return true
        case .move:
            guard panel.captionPlacement.choose(request, current: current) else {
                warning("Точка за пределами экрана. Укажите место курсором или в процентах.")
                return false
            }
            renderCaptions(expanded: false)
            return true
        case .hide:
            setVideoText(false)
            captionsEnabled = false
            translation = nil
            translator.stop()
            if voice.dictating { voice.stop() }
            panel.clearCaptions()
            return true
        case .history:
            captionsEnabled = true
            renderCaptions(expanded: true)
            return true
        case .show, .original, .translate: break
        }
        let pair: VideoTranslation?
        if case .translate(let requested) = request.action {
            guard translator.available(requested) && OfflineSpeech.available(requested.source) else {
                warning("Для перевода нужна сборка с локальными моделями --offline-translation.")
                return false
            }
            pair = requested
        } else {
            pair = nil
        }
        if request.action == .original && panel.playback == .off { return false }
        guard panel.videoPlacement.choose(request, current: current) else {
            warning("Точка за пределами экрана. Укажите место курсором или в процентах.")
            return false
        }
        if request.videoText && panel.videoPlacement.fixedVideo == nil {
            videoLabels.stop()
            videoApplication = NSWorkspace.shared.frontmostApplication
        }
        if panel.playback == .off {
            guard !panel.busy else { warning("Включите звук видео после завершения задачи."); return false }
            enablePlayback(show: true, translate: pair, videoText: request.videoText)
            return panel.playback != .off
        }
        guard panel.playback == .listening else { return false }
        let selected = pair?.source ?? playbackLanguage
        guard selected == playbackLanguage || !panel.busy else {
            warning("Сменить язык видео можно после завершения задачи.")
            return false
        }
        if voice.dictating { voice.stop() }
        if pair != nil { settings.set(selected, forKey: "playbackLanguage") }
        if selected != playbackLanguage {
            let fixed = panel.videoPlacement.fixedVideo, owner = videoApplication
            stopPlayback()
            if let fixed { panel.videoPlacement.pinVideo(fixed) }
            videoApplication = owner
            setVideoText(request.videoText)
            playbackLanguage = selected
            captionsEnabled = true
            translation = pair
            startPlayback()
        } else {
            setVideoText(request.videoText)
            captionsEnabled = true
            if pair != translation { translator.stop() }
            translation = pair
            renderCaptions(expanded: false)
        }
        return true
    }

    private func renderCaptions(expanded: Bool? = nil) {
        if let dictation = dictation {
            panel.showCaptions(dictation.text, source: .microphone, expanded: expanded)
            return
        }
        guard captionsEnabled, let transcript = computerAudio.current else { return }
        if let pair = translation {
            translator.start(pair)
            guard translation == pair else { return }
            let display = translator.render(transcript, preview: true)
            guard translation == pair else { return }
            panel.showCaptions(display, source: .translation(pair), expanded: expanded)
            if translateVideoText && pair == .toRussian && !videoPicker.active && panel.live == .running {
                let placement = panel.videoPlacement
                videoLabels.start(fixed: placement.fixedVideo, application: videoApplication,
                                  cursor: placement.position.followsPlayer ? placement.anchor.pointer : NSEvent.mouseLocation)
            }
        } else {
            panel.showCaptions(transcript, expanded: expanded)
        }
    }

    // The local stream requires an explicit menu action and a visible panel.
    // It never survives a quit, a hidden panel or a change of sharing scope.
    private func enableLive() {
        guard !panel.busy, panel.live == .off, listing == nil else { return }
        if voice.activation == .disabled { voice.stop() }
        else { voice.pauseForActivation() }
        panel.show()
        guard CGPreflightScreenCaptureAccess() else {
            warning("Откройте «Доступ к экрану и управлению…» в меню слева и разрешите Codex Vision запись экрана.")
            return
        }
        guard approve("Постоянно видеть экран?",
            "Пока виден LIVE, Mac обновляет кадр всех мониторов в памяти. Между задачами кадры остаются на Mac. Codex получает экран с командой и при выполнении шагов. В режиме управления с быстрыми командами он может дополнительно получить активное окно. Это расходует лимит и может раскрыть личные данные. По запросу можно увидеть и перекрытое окно.\n\nДля остановки нажмите LIVE или дважды Esc.",
            action: "Включить") else { return }
        beginLive()
    }

    private func beginLive() {
        guard panel.isVisible, !panel.busy, session.start(guide: guide) else { return }
        if panel.hoverInput && panel.field.stringValue.isEmpty { panel.releaseFocus() }
        recap?.invalidate()
        sharedDisplays = displays
        setScope("desktop")
        panel.live = .starting
        panel.status = "Подключаю экран…"
        tray.button?.image = symbol("display", 15, .semibold)
        tray.button?.toolTip = "Codex Vision · LIVE"
        session.startLive()
    }

    private func endLive(silent: Bool = false) {
        guard panel.live != .off else { return }
        voice.stop()
        stopPlayback()
        // Close the private pipe before dismissing the indicator. Any late
        // events from the previous process are ignored by Session.accept.
        session.close()
        connected = false
        waitingForLive = nil
        sharedDisplays.removeAll()
        listing = nil
        questionAfterPick = nil
        cancelPreview()
        panel.live = .off
        tray.button?.image = symbol("cursorarrow.rays", 15, .semibold)
        finishTask()
        setScope("")
        if !silent { panel.display("Трансляция остановлена.") }
    }

    private func enableDesktop() -> Bool {
        if scope == "desktop" { return true }
        voice.stop()
        guard approve("Показывать рабочий стол и другие окна?",
                      "При запросах к модели Codex получит снимок всех мониторов и список открытых окон. Для запрошенного приложения он сможет получить отдельный снимок, даже если окно перекрыто. На экране могут быть личные данные. Режим действует до скрытия панели или смены области.",
                      action: "Показать") else { return false }
        setScope("desktop")
        return true
    }

    private func requestWindows(_ kind: ScreenRequest, question: String? = nil, preview: UInt64 = 0, phrase: String = "") {
        guard !panel.busy, listing == nil else { return }
        if kind == .editorView || kind == .none { voice.stop() }
        if !panel.isVisible { panel.show() }
        guard session.start(guide: guide) else { return }
        listing = kind
        questionAfterPick = question
        panel.status = "Ищу окна…"
        session.listWindows(preview: preview, phrase: phrase, scope: scope)
    }

    private func handleWindows(_ windows: [PanelWindow]) {
        guard let request = listing else { return }
        listing = nil
        panel.status = ""
        guard !panel.busy, panel.isVisible else { questionAfterPick = nil; return }
        let editor = request == .editorStatus || request == .editorView
        let entries = editor ? windows.filter { $0.isEditor } : windows
        guard !entries.isEmpty else {
            questionAfterPick = nil
            warning(editor ? "Не нашёл окон Visual Studio Code в списке macOS. Откройте или разверните окно редактора." : "macOS не вернула доступных окон.")
            return
        }
        if request == .inventory || request == .editorStatus {
            let groups = Dictionary(grouping: entries, by: { $0.app })
            let lines = groups.keys.sorted().map { app -> String in
                let group = groups[app]!
                let suffix = group.allSatisfy { $0.on_screen == false } ? " · вне текущего экрана" : ""
                return app + (group.count > 1 ? " (\(group.count))" : "") + suffix
            }
            let lead = editor ? "VS Code открыт. " : ""
            panel.display(lead + lines.joined(separator: "\n") + "\n\nДля просмотра выберите «Выбрать окно…» в меню слева.")
            return
        }
        let choices = NSMenu()
        let header = NSMenuItem(title: "Выберите окно для Codex", action: nil, keyEquivalent: "")
        header.isEnabled = false
        choices.addItem(header)
        choices.addItem(.separator())
        for w in entries {
            let item = NSMenuItem(title: w.name, action: #selector(pickWindow(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = w
            item.state = w.id == scope ? .on : .off
            choices.addItem(item)
        }
        if !choices.popUp(positioning: nil, at: NSPoint(x: -4, y: -8), in: panel.menuButton) {
            questionAfterPick = nil
        }
    }

    @objc private func pickWindow(_ sender: NSMenuItem) {
        guard let w = sender.representedObject as? PanelWindow, !panel.busy else { return }
        let question = questionAfterPick
        questionAfterPick = nil
        let caveat = w.on_screen == false ? " Окно вне текущего экрана. macOS может вернуть последний кадр или не показать содержимое." : ""
        guard approve("Показать Codex окно \(w.app)?", "При запросе к модели будет передан отдельный снимок выбранного окна. Переключать приложения для просмотра не требуется.\(caveat)", action: "Выбрать") else { return }
        setScope(w.id, name: w.app)
        if let text = question { submit(text, routed: true) }
        else { panel.show(focus: true) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        func item(_ title: String, _ id: String, checked: Bool = false, enabled: Bool = true, in parent: NSMenu? = nil) {
            let item = NSMenuItem(title: title, action: #selector(choose(_:)), keyEquivalent: "")
            item.representedObject = id
            item.target = self
            item.state = checked ? .on : .off
            item.isEnabled = enabled
            (parent ?? menu).addItem(item)
        }
        func submenu(_ title: String) -> NSMenu {
            let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let list = NSMenu()
            list.autoenablesItems = false
            row.submenu = list
            menu.addItem(row)
            return list
        }
        func header(_ text: String) {
            menu.addItem(.separator())
            item(text, "-", enabled: false)
        }
        item("Codex Vision     \(shortcuts.label)", "show")
        let personal = submenu("Персонализация")
        item("Персональные инструкции…", "preferences", checked: !preferences.isEmpty,
             enabled: !panel.busy && listing == nil && panel.live == .off, in: personal)
        if panel.live != .off { item("Для изменения инструкций остановите LIVE", "-", enabled: false, in: personal) }
        item("Вызов панели…    \(shortcuts.label)", "hotkey", enabled: !panel.busy, in: personal)
        personal.addItem(.separator())
        for (title, values) in [("Фон ответов", ReplyTheme.Paper.allCases.map { ($0.title, "paper-" + $0.rawValue, $0 == panel.replyTheme.paper) }),
                                ("Текст ответов", ReplyTheme.Ink.allCases.map { ($0.title, "ink-" + $0.rawValue, $0 == panel.replyTheme.ink) }),
                                ("Размер текста ответов", ReplyTheme.Size.allCases.map { ($0.rawValue, "size-" + $0.rawValue, $0 == panel.replyTheme.size) }),
                                ("Расположение ответов", CaptionPosition.allCases.filter { !$0.followsPlayer }.map { ($0.rawValue, "replyAt-" + $0.rawValue, $0 == panel.replyPlacement.position) })] {
            let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let colors = NSMenu()
            colors.autoenablesItems = false
            for (name, id, selected) in values { item(name, id, checked: selected, in: colors) }
            row.submenu = colors
            personal.addItem(row)
        }
        item("Сбросить цвета", "resetColors", in: personal)
        let limits = submenu("Лимиты Codex")
        let available = connected ? usage.filter { $0.valid(at: Date()) } : []
        if available.isEmpty { item(connected ? "Нет данных от Codex" : "Нет подключения", "-", enabled: false, in: limits) }
        for window in available {
            item(window.title, "-", enabled: false, in: limits)
            if let reset = window.resetText { item(reset, "-", enabled: false, in: limits) }
        }
        limits.addItem(.separator())
        item("Обновить", "readUsage", enabled: connected, in: limits)
        item("Спрашивать при 50% и 100%", "confirmUsage", checked: settings.bool(forKey: "confirmUsage"), in: limits)
        if panel.busy { item("Уточнить текстом", "edit") }
        let micTitle = panel.preparingVoice ? "Отменить включение микрофона" :
            (panel.waitingForVoice ? "Выключить микрофон полностью" : "Микрофон    ⌘D")
        item(micTitle, "mic", checked: voice.listening && !panel.waitingForVoice)
        let wakeEnabled = settings.bool(forKey: wakeSetting)
        item("Включать голосом…", "voiceActivation", checked: wakeEnabled,
             enabled: wakeEnabled || (!panel.busy && !voice.dictating && !panel.preparingVoice && voice.supportsActivation))
        if panel.busy { item("Остановить только задачу", "cancelTask", enabled: !cancelling) }
        if panel.busy || voice.requested { item("Остановить    Esc Esc", "stop") }
        header("Что видит Codex")
        item(panel.live == .off ? "Постоянно видеть экран…" : "Остановить трансляцию", "live",
             checked: panel.live != .off, enabled: panel.live != .off || (!panel.busy && listing == nil))
        item(panel.playback == .off ? "Слышать звук компьютера…" : "Перестать слушать компьютер", "playback",
             checked: panel.playback != .off,
             enabled: panel.playback != .off || (!panel.busy && panel.live != .starting && listing == nil))
        let playbackSettings = submenu("Язык видео")
        for (locale, title) in [("ru-RU", "Русский"), ("en-US", "English")] {
            item(title, "video-" + locale, checked: playbackLanguage == locale,
                 enabled: !panel.busy && panel.playback != .starting && OfflineSpeech.available(locale), in: playbackSettings)
        }
        let analysis = submenu("Заметки и проверка фактов")
        let heard = panel.playback == .listening
        item(notes.recording ? "Сохранить и закончить заметки" : "Вести заметки в Документах", "notes",
             checked: notes.recording, enabled: notes.recording || (!notes.saving && !panel.busy && panel.playback != .starting), in: analysis)
        item("Конспект за последнюю минуту", "summarize", enabled: heard && !notes.recording && !notes.saving, in: analysis)
        item("Показать заметки", "showNotes", enabled: notes.location != nil, in: analysis)
        item("Это правда?", "check", enabled: heard && !panel.busy, in: analysis)
        item("Проверить с источниками", "sources", enabled: heard && !panel.busy, in: analysis)
        let captions = submenu("Субтитры и перевод")
        item(voice.dictating ? "Остановить диктовку" : "Выводить мою речь", "dictate",
             checked: voice.dictating, enabled: !panel.busy && OfflineSpeech.available(voice.language), in: captions)
        item("Субтитры на языке видео", "original", checked: panel.playback == .listening &&
             captionsEnabled && !voice.dictating && translation == nil, enabled: panel.playback != .starting, in: captions)
        for pair in VideoTranslation.allCases {
            item(pair.name, "translate-" + pair.rawValue, checked: !voice.dictating && captionsEnabled && !translateVideoText && translation == pair,
                 enabled: translator.available(pair) && panel.playback != .starting &&
                    (!panel.busy || playbackLanguage == pair.source), in: captions)
        }
        item("Английская речь и надписи → русский", "videoText", checked: translateVideoText && !voice.dictating,
             enabled: translator.available(.toRussian) && panel.playback != .starting &&
                (!panel.busy || playbackLanguage == "en-US"), in: captions)
        item("Выбрать область видео…", "videoRegion", checked: panel.videoPlacement.fixedVideo != nil,
             enabled: !voice.dictating && panel.playback != .starting, in: captions)
        if panel.videoPlacement.fixedVideo != nil {
            item("Находить плеер автоматически", "autoVideo", in: captions)
        }
        let placement = submenu("Где показывать текст")
        for position in CaptionPosition.allCases {
            item(position.rawValue, "caption-" + position.rawValue,
                 checked: panel.captionPlacement.position == position && panel.captionPlacement.anchor.manual == nil, in: placement)
        }
        if voice.dictating {
            item("Показать расшифровку", "captions")
        } else if panel.playback == .listening {
            item("Живые субтитры", "subtitleToggle", checked: captionsEnabled)
            item("Показать расшифровку", "captions")
        }
        item("Активное окно", "active", checked: scope.isEmpty, enabled: !panel.busy)
        item("Весь рабочий стол и окна…", "desktop", checked: scope == "desktop" && panel.live == .off, enabled: !panel.busy)
        item("Выбрать окно…", "chooseWindow", checked: !scope.isEmpty && scope != "desktop", enabled: !panel.busy)
        item("Какие окна открыты?", "windows", enabled: !panel.busy)
        header("Работа с приложениями")
        item("Только подсказки", "guide", checked: guide, enabled: !panel.busy)
        item("Управлять Mac…", "assist", checked: !guide, enabled: !panel.busy)
        item("Быстрые команды на Mac", "quick", checked: quick, enabled: !panel.busy)
        item("Обновлять кадр во время задачи…", "feed", checked: feed || panel.live != .off,
             enabled: !panel.busy && panel.live == .off)
        if offline != nil { item("Codex недоступен · только быстрые команды", "-", enabled: false) }
        if !models.isEmpty {
            header("Codex")
            let modelItem = NSMenuItem(title: model, action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for name in models.keys.sorted(by: >) {
                let choice = NSMenuItem(title: name, action: #selector(selectModel(_:)), keyEquivalent: "")
                choice.target = self
                choice.state = name == model ? .on : .off
                submenu.addItem(choice)
            }
            modelItem.submenu = submenu
            modelItem.isEnabled = !panel.busy
            menu.addItem(modelItem)
            item("Приоритетная обработка…", "priority", checked: priority, enabled: !panel.busy && models[model] == true)
        }
        menu.addItem(.separator())
        let speeds = submenu("Скорость курсора")
        for (id, name) in [("smooth","Плавно"), ("fast","Обычно"), ("rapid","Быстро")] {
            item(name, id, checked: speed == id, enabled: !panel.busy, in: speeds)
        }
        let speech = submenu("Распознавание речи")
        item(OfflineSpeech.available("ru-RU") ? "Русский · на Mac" : "Русский", "ru-RU", checked: voice.language == "ru-RU", in: speech)
        item(OfflineSpeech.available("en-US") ? "English · на Mac" : "English", "en-US", checked: voice.language == "en-US", in: speech)
        item("Разрешить распознавание у Apple…", "apple", checked: voice.allowAppleService, in: speech)
        let positions = submenu("Расположение")
        item("Показывать ввод при наведении", "hoverInput", checked: panel.hoverInput, in: positions)
        positions.addItem(.separator())
        for (id,name) in [("left","Слева"),("center","По центру"),("right","Справа")] {
            item(name, id, checked: panel.position == id, in: positions)
        }
        menu.addItem(.separator())
        item("Доступ к экрану и управлению…", "permissions", enabled: !panel.busy)
        if !CGPreflightScreenCaptureAccess() || !AXIsProcessTrusted() {
            item("Показать эту сборку в Finder", "revealApp", enabled: !panel.busy)
        }
        if shortcuts.shortcut == nil && !CGPreflightListenEventAccess() && !AXIsProcessTrusted() {
            item("Разрешить вызов по Fn…", "fn", enabled: !panel.busy)
        }
        if !overlay.marks.isEmpty { item("Убрать последний рисунок", "removeHint") }
        item("Очистить подсказки", "clear")
        item("Новый диалог", "reset", enabled: !panel.busy)
        item("Скрыть панель", "hide")
        item("Завершить Codex Vision", "quit")
    }

    private func setTheme(_ change: ReplyTheme.Change) {
        panel.replyTheme.apply(change)
        overlay.avoidPanels()
        settings.set(panel.replyTheme.paper.rawValue, forKey: "replyPaper")
        settings.set(panel.replyTheme.ink.rawValue, forKey: "replyInk")
        settings.set(panel.replyTheme.size.rawValue, forKey: "replySize")
        if panel.isVisible && !panel.busy && panel.feedback == nil {
            panel.display("Так будет выглядеть ответ. **Выделение** и `код` сохраняются.", kind: .answer("sample"))
        }
    }

    private func confirmUsage() -> Bool {
        guard connected, settings.bool(forKey: "confirmUsage") else { return true }
        let warnings = usage.compactMap { $0.warning(at: Date(), settings: settings) }
        guard !warnings.isEmpty else { return true }
        voice.stop()
        let lines = warnings.map { $0.title }.joined(separator: "\n")
        guard approve("Продолжить работу?", lines + "\n\nЗапросы к модели расходуют лимит. При его исчерпании могут использоваться кредиты.", action: "Продолжить") else { return false }
        for warning in warnings { settings.set(warning.stamp, forKey: warning.key) }
        return true
    }

    private func watchPermissions() {
        permissionCheck?.invalidate()
        let initial = AccessState.current
        var last = initial
        var message = initial.message(guide: guide)
        panel.display(message)
        guard !initial.complete else { return }
        let deadline = Date().addingTimeInterval(90)
        permissionCheck = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self = self, Date() < deadline, !self.panel.busy,
                  self.panel.feedback?.showing(message) == true else { timer.invalidate(); return }
            let state = AccessState.current
            if state != last {
                last = state
                message = state.message(guide: self.guide)
                self.panel.display(message)
            }
            if state.complete { timer.invalidate() }
        }
    }

    private func approve(_ title: String, _ body: String, action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.addButton(withTitle: "Отмена")
        alert.addButton(withTitle: action)
        return alert.runModal() == .alertSecondButtonReturn
    }

    @objc private func selectModel(_ sender: NSMenuItem) {
        guard !panel.busy, models[sender.title] != nil else { return }
        model = sender.title
        priority = false
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if id.hasPrefix("caption-"), let position = CaptionPosition(rawValue: String(id.dropFirst(8))) {
            setCaptions(CaptionRequest(.move, position))
            return
        }
        if id.hasPrefix("translate-"), let pair = VideoTranslation(rawValue: String(id.dropFirst(10))) {
            setCaptions(CaptionRequest(.translate(pair)))
            return
        }
        if id.hasPrefix("paper-"), let value = ReplyTheme.Paper(rawValue: String(id.dropFirst(6))) {
            setTheme(.paper(value))
            return
        }
        if id.hasPrefix("ink-"), let value = ReplyTheme.Ink(rawValue: String(id.dropFirst(4))) {
            setTheme(.ink(value))
            return
        }
        if id.hasPrefix("size-"), let value = ReplyTheme.Size(rawValue: String(id.dropFirst(5))) {
            setTheme(.size(value))
            return
        }
        if id.hasPrefix("replyAt-"), let value = CaptionPosition(rawValue: String(id.dropFirst(8))) {
            panel.replyPlacement.choose(value)
            panel.placeFeedback()
            overlay.avoidPanels()
            return
        }
        switch id {
        case "resetColors": setTheme(.reset)
        case "readUsage": session.readUsage()
        case "confirmUsage": settings.set(!settings.bool(forKey: "confirmUsage"), forKey: "confirmUsage")
        case "hotkey":
            guard !panel.busy else { return }
            voice.stop()
            LivePreferences.changeShortcut(shortcuts, settings: settings)
        case "preferences":
            guard !panel.busy, panel.live == .off, listing == nil else { return }
            voice.stop()
            guard let value = LivePreferences.edit(preferences), value != preferences else { return }
            if value.isEmpty { settings.removeObject(forKey: "personalInstructions") }
            else { settings.set(value, forKey: "personalInstructions") }
            session.close()
            connected = false
            panel.clearMessage()
            if panel.isVisible { session.start(guide: guide) }
        case "revealApp":
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        case "live": if panel.live == .off { enableLive() } else { endLive() }
        case "playback": if panel.playback == .off { enablePlayback() } else { stopPlayback() }
        case "notes": handleMedia(notes.recording ? .finishNotes : .startNotes)
        case "summarize": handleMedia(.summarize)
        case "showNotes": handleMedia(.showNotes)
        case "check": handleMedia(.check)
        case "sources": handleMedia(.sources)
        case "dictate": if voice.dictating { voice.stop() } else { beginDictation(nil) }
        case "original": setCaptions(.show)
        case "videoText":
            setCaptions(translateVideoText ? CaptionRequest(.hideLabels) :
                CaptionRequest(.translate(.toRussian), .nearVideo, videoText: true))
        case "videoRegion": setCaptions(CaptionRequest(.selectVideo))
        case "autoVideo": setVideoArea(nil)
        case "subtitleToggle":
            if captionsEnabled { setCaptions(.hide) }
            else { setCaptions(.show) }
        case "captions": setCaptions(.history)
        case "video-ru-RU", "video-en-US":
            let language = String(id.dropFirst("video-".count))
            guard !panel.busy, language != playbackLanguage, OfflineSpeech.available(language) else { return }
            playbackLanguage = language
            settings.set(language, forKey: "playbackLanguage")
            if panel.playback == .listening {
                stopPlayback()
                startPlayback()
            }
        case "active": endLive(silent: true); voice.stop(); setScope(""); present()
        case "desktop": endLive(silent: true); if enableDesktop() { present() }
        case "chooseWindow": endLive(silent: true); requestWindows(.none)
        case "windows": requestWindows(.inventory)
        case "show": present()
        case "edit": shortcuts.edit()
        case "hide": hide()
        case "mic":
            if !panel.isVisible { panel.show() }
            toggleVoice()
        case "voiceActivation": toggleVoiceActivation()
        case "cancelTask":
            guard panel.busy, !cancelling else { return }
            customMessage = "Задача остановлена без повтора."
            takeoverApp = nil
            stop(manual: true, keepMicrophone: true)
        case "stop": stop()
        case "quit": NSApp.terminate(nil)
        case "removeHint": overlay.remove(at: overlay.marks.count - 1)
        case "clear": overlay.clear(); panel.clearMessage()
        case "fn":
            let allowed = CGRequestListenEventAccess()
            panel.show()
            panel.display(allowed ? "Для вызова панели нажмите и отпустите Fn." :
                "Разрешите Codex Vision отслеживание ввода в настройках конфиденциальности macOS. Затем перезапустите панель.")
        case "permissions":
            voice.stop()
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
            if !AXIsProcessTrusted() {
                let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            }
            panel.show()
            watchPermissions()
        case "guide", "assist", "reset":
            if (id == "guide" && guide) || (id == "assist" && !guide) { return }
            let keepAudio = id != "reset" && panel.playback == .listening && panel.live == .running &&
                panel.isVisible && sharedDisplays == displays
            if keepAudio { voice.pauseForPlaybackConsent() }
            defer { if keepAudio && panel.live != .starting { voice.finishPlaybackConsent() } }
            if id == "assist" && guide {
                if !keepAudio { voice.stop() }
                guard let config = Session.config else {
                    panel.show()
                    warning("Не найден локальный конфиг assist. Откройте раздел Live в README.")
                    return
                }
                let sound = panel.playback == .off ? "" : "Звук компьютера останется включённым. Команды для Mac не получают расшифровку. Вопрос о речи обрабатывается в отдельном диалоге без управления.\n\n"
                let microphone = voice.requested ? "Командный микрофон продолжит работу. Через колонки речь из видео может попасть в команды.\n\n" : ""
                guard approve("Разрешить управление Mac?", sound + microphone + "Будут действовать список приложений, лимиты и правила подтверждения из \(config). Если подтверждения выключены, действия могут выполняться сразу. Дважды нажмите Esc для остановки.", action: "Разрешить") else { return }
            }
            if id != "reset" {
                guide = id == "guide"
                if panel.isVisible && panel.live == .running && sharedDisplays == displays {
                    // Changing input policy replaces the helper. Keep the
                    // user's existing sharing scope and the red stop control.
                    if !keepAudio { voice.stop() }
                    cancelCheck()
                    playbackUpdate?.invalidate()
                    playbackUpdate = nil
                    panel.releaseFocus()
                    videoLabels.stop()
                    session.close()
                    connected = false
                    panel.guide = guide
                    panel.live = .starting
                    beginLive()
                    return
                }
            }
            hide()
            panel.guide = guide
            panel.show(focus: true)
            session.start(guide: guide)
        case "quick":
            quick.toggle()
            settings.set(!quick, forKey: "disableQuick")
        case "priority":
            if !priority && !approve("Включить приоритет Codex?", "Модель может отвечать быстрее, но доступный лимит может расходоваться быстрее. Параметр действует до смены модели или выхода из приложения.", action: "Включить") { return }
            priority.toggle()
        case "feed":
            if !feed && !approve("Обновлять кадр во время задачи?", "При обращении к модели в Codex уйдёт снимок выбранной области. Затем при изменениях могут уйти ещё кадры, всего до 12 автоматических снимков за задачу. Это расходует лимит Codex. В кадр могут попасть личные данные.", action: "Включить") { return }
            feed.toggle()
            settings.set(feed, forKey: "feed")
        case "smooth","fast","rapid":
            speed = id
            voice.rapid = speed == "rapid"
            settings.set(id, forKey: "speed")
            voice.prepare()
        case "ru-RU","en-US":
            voice.stop()
            voice.language = id
            settings.set(id, forKey: "language")
            voice.prepare()
        case "apple":
            voice.stop()
            if !voice.allowAppleService && !approve("Разрешить обработку речи у Apple?", "macOS сможет отправлять звук в службу распознавания речи Apple. В Codex передаётся текст команды.", action: "Разрешить") { return }
            voice.allowAppleService.toggle()
            settings.set(voice.allowAppleService, forKey: "appleSpeech")
        case "hoverInput":
            panel.hoverInput.toggle()
            settings.set(!panel.hoverInput, forKey: "pinInput")
        case "left","center","right":
            panel.position = id
            settings.set(id, forKey: "position")
            panel.show()
        default: break
        }
    }
}
