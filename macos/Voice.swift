import AppKit
import AVFoundation
import Speech

// Require both a stable transcription and a quiet microphone. The delay
// starts with the end of audible speech, not a late recognition callback.
struct Endpoint {
    var changed = 0.0
    var heard = 0.0
    var fast = false
    mutating func sample(_ level: CGFloat, now: Double) {
        if level > 0.10 { heard = now }
    }
    func ready(_ now: Double, shortQuery: Bool = false) -> Bool {
        let quiet = fast ? (shortQuery ? CommandPause.shortSilence : 0.38) : 0.62
        let stable = fast ? (shortQuery ? CommandPause.shortStability : 0.25) : 0.40
        return changed > 0 && now - changed >= stable && now - heard >= quiet
    }
}

// Match only the app slot of a spoken request. Never rewrite a dictated
// sentence, invent an action verb or change any follow-up.
enum SpokenAppNames {
    static let hints = ["Figma", "Фигма", "Фигму", "Фигме", "Фигмы", "VS Code", "Visual Studio Code",
                        "Telegram", "Discord", "Photoshop"]

    private static let target = try! NSRegularExpression(pattern: #"""
        ^\s*(?:(?:эй|кодекс|codex|ну|а|теперь|давай(?:те)?|пожалуйста|можешь|можете)[\s,]+)*
        (?<action>перейди(?:те)?|перейти|перейд[её]м|переключи(?:сь|те(?:сь)?|ться)?|
            зайди(?:те)?|зайти|вернись|верн[её]мся|вернуться|открой(?:те)?|открыть|
            запусти(?:те)?|запустить|покажи(?:те)?|найди(?:те)?|выбери(?:те)?)
        (?:[\s,]+(?:мне|нас|меня|пожалуйста|сейчас|обратно|снова))*[\s,]+
        (?:(?:в|во|на)\s+)?(?:(?<kind>приложение|программу|редактор|окно|вкладку)\s+)?
        (?<name>фигм[ауые]|фигмой|фиг\s+(?:му|ма|мы|ме|мо|мою|мой|мои)|фигу|фильм[уаые]|
            ма|мы|му|ви\s+эс\s+код|визуал\s+студи[оя]\s+код|
            телеграмм?|фотошоп|дискорд|дис\s+корд|диска\s+р[дт]|дис\s+канд)
        (?=$|[\s,!?…]|\.(?:\s|$))
        """#, options: [.caseInsensitive, .allowCommentsAndWhitespace])

    static func correct(_ text: String, language: String, preview: String = "") -> String {
        guard language == "ru-RU",
              let match = target.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(withName: "name"), in: text) else { return text }
        func group(_ key: String) -> String {
            Range(match.range(withName: key), in: text).map { text[$0].lowercased() } ?? ""
        }
        let name = text[range].lowercased()
        if name.hasPrefix("ви") { return text.replacingCharacters(in: range, with: "VS Code") }
        if name.hasPrefix("телеграм") || name == "фотошоп" || name.hasPrefix("дис") {
            let action = group("action")
            guard ["перей", "переключ", "зай", "верн", "откр", "запу"].contains(where: action.hasPrefix),
                  !["окно", "вкладку"].contains(group("kind")) else { return text }
            if name.contains(" ") {
                // A split name is too ambiguous inside a longer request.
                let tail = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                guard tail.isEmpty, action.hasPrefix("переключ") || action.hasPrefix("перей") else { return text }
            }
            let app = name.hasPrefix("дис") ? "Discord" : (name == "фотошоп" ? "Photoshop" : "Telegram")
            return text.replacingCharacters(in: range, with: app)
        }
        let corrected = text.replacingCharacters(in: range, with: "Figma")
        switch name {
        case "мы", "ма", "му":
            // Sometimes Vosk drops «фиг» from «фиг мы» at the final boundary.
            // Never infer an action or recover words from another sentence.
            return corrected == preview ? corrected : text
        case "фильма", "фильмы", "фильме":
            let kind = group("kind")
            guard ["приложение", "программу", "редактор"].contains(kind)
                || (kind == "окно" && name == "фильмы") else { return text }
        case "фигу", "фильму":
            if ["покаж", "найд", "выбер"].contains(where: group("action").hasPrefix) {
                let rest = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                guard name == "фильму", rest.isEmpty || rest.lowercased() == "пожалуйста" else { return text }
            }
        default: break
        }
        return corrected
    }
}

// Confusions observed with the small Russian decoder. Only repair complete
// local presentation commands, never arbitrary dictation or action verbs.
enum SpokenPanelCommands {
    static func correct(_ raw: String, language: String) -> String {
        guard language == "ru-RU", raw.utf8.count <= 160 else { return raw }
        switch raw {
        case "покажи центра окна": return "покажи центр окна"
        case "покажи центра этого окна": return "покажи центр этого окна"
        case "какие об на открыты", "какие об на открытой", "какие окна открытой": return "какие окна открыты"
        case "убери последние рисунок": return "убери последний рисунок"
        case "сброс цвета ответов": return "сбрось цвета ответов"
        default: break
        }
        let words = raw.split(separator: " ")
        guard words.count == 4, let tail = words.last, tail.allSatisfy({ $0.isLetter }) else { return raw }
        switch words.prefix(3).joined(separator: " ") {
        case "сделай текст ответ":
            if ["белым", "черным", "чёрным", "желтым", "жёлтым", "зеленым", "зелёным", "розовым", "синим"].contains(String(tail)) {
                return "сделай текст ответа " + tail
            }
        case "об виде кнопку", "об веди кнопку": return "обведи кнопку " + tail
        case "почерк не кнопку": return "подчеркни кнопку " + tail
        default: break
        }
        return raw
    }
}

// The main thread can invalidate queued audio without waiting for Vosk.
// Loading and processing run exclusively on the serial decoder queue.
final class MicrophoneDecoder {
    var playbackEcho: PlaybackEcho?
    private let lock = NSLock()
    private var current: Int?
    private var local: (language: String, model: OfflineSpeech)?
    private var prepared: (rate: Double, stream: SpeechStream)?

    func select(_ token: Int?) {
        lock.lock()
        current = token
        lock.unlock()
    }

    private func accepts(_ token: Int?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return current == token
    }

    private func load(_ language: String, contents: URL) throws {
        if local?.language != language {
            prepared = nil
            local = (language, try OfflineSpeech(language: language, contents: contents))
        }
    }

    private func freshStream(language: String, rate: Double, rapid: Bool) throws -> SpeechStream {
        guard let model = local?.model else { throw OfflineSpeech.Failure.unavailable }
        let stream = try model.stream(rate: rate, rapid: rapid)
        if language == "ru-RU" { try stream.primeMicrophone() }
        return stream
    }

    // Warm up on the serial decoder queue, without opening the audio device.
    // Only an unused stream containing synthetic silence may enter this slot.
    func prepare(language: String, rate: Double?, contents: URL = OfflineSpeech.contents) throws {
        guard accepts(nil) else { return }
        try load(language, contents: contents)
        guard accepts(nil), let rate = rate, prepared?.rate != rate else { return }
        prepared = (rate, try freshStream(language: language, rate: rate, rapid: true))
    }

    func stream(_ token: Int, language: String, rate: Double, rapid: Bool,
                contents: URL = OfflineSpeech.contents) throws -> SpeechStream? {
        guard accepts(token) else { return nil }
        try load(language, contents: contents)
        guard accepts(token) else { return nil }
        let ready = prepared
        prepared = nil
        if rapid, let ready = ready, ready.rate == rate { return ready.stream }
        let stream = try freshStream(language: language, rate: rate, rapid: rapid)
        return accepts(token) ? stream : nil
    }

    func process(_ token: Int, stream: SpeechStream, pcm: [Int16], level: CGFloat,
                 dictating: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws -> SpeechStream.Update? {
        guard accepts(token) else { return nil }
        if !dictating, playbackEcho?.matches(pcm, rate: stream.rate, now: now) == true {
            // Preserve silence duration so the speaker cannot hold a real
            // command open after the user finishes talking.
            return try stream.process([Int16](repeating: 0, count: pcm.count), level: 0, command: true)
        }
        return try stream.process(pcm, level: level, segmentLimit: dictating ? 12 : .infinity,
                                  command: !dictating)
    }
}

// Only a complete command from the panel's text or voice input may change
// the microphone. A pending permission prompt already counts as requested.
enum MicrophoneCommand {
    case toggle, enable, disable, fullStop

    static func parse(_ raw: String) -> Self? {
        guard raw.utf8.count <= 120 else { return nil }
        let words = raw.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!…")))
            .split(whereSeparator: { $0.isWhitespace || $0 == "," }).joined(separator: " ")
        switch words {
        case "микрофон", "переключи микрофон", "microphone", "toggle microphone":
            return .toggle
        case "включи микрофон", "включить микрофон", "микрофон включи", "микрофон вкл",
             "microphone on", "turn on the microphone", "turn on microphone", "unmute microphone":
            return .enable
        case "выключи микрофон", "выключить микрофон", "отключи микрофон", "отключить микрофон",
             "микрофон выключи", "микрофон отключи", "микрофон выкл",
             "microphone off", "turn off the microphone", "turn off microphone", "mute microphone":
            return .disable
        case "выключи микрофон полностью", "полностью выключи микрофон",
             "отключи микрофон полностью", "полностью отключи микрофон":
            return .fullStop
        default: return nil
        }
    }

    func enabled(requested: Bool) -> Bool {
        switch self {
        case .toggle: return !requested
        case .enable: return true
        case .disable, .fullStop: return false
        }
    }
}

// A local, opt-in mode for a user-started microphone session. While waiting, only a
// complete, standalone wake phrase or a stop can cross the decoder queue.
enum VoiceActivation {
    case disabled, waiting, active
    static let waitLimit: TimeInterval = 5 * 60

    func idleLimit(live: Bool) -> TimeInterval? {
        if self == .waiting { return live ? nil : Self.waitLimit }
        return 55
    }

    enum Event { case resume, stop }

    static func event(_ update: SpeechStream.Update) -> Event? {
        guard update.complete else { return nil }
        let text = update.text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("включи"), MicrophoneCommand.parse(text) == .enable { return .resume }
        if text == "стоп" || MicrophoneCommand.parse(text) == .fullStop { return .stop }
        return nil
    }
}

// Speech authorization and audio capture start only on a microphone gesture
// or an explicit local command.
// The local helper receives text for previews and completed commands. Audio
// buffers stay in the speech recognizer. Apple service requires separate opt-in.
final class Voice {
    var onText: (String) -> Void = { _ in }
    var onPhrase: (String) -> Void = { _ in }
    var onStop: () -> Void = {}
    var onProblem: (String) -> Void = { _ in }
    var onLevel: (CGFloat) -> Void = { _ in }
    var onListening: (Bool) -> Void = { _ in }
    var liveActive: () -> Bool = { false }
    var onPreparing: () -> Void = {}
    var onDictation: (SpeechStream.Update) -> Void = { _ in }
    var onDictationEnd: () -> Void = {}
    private(set) var dictating = false
    // Accessed only on the decoder queue. Limit the length of continuous
    // dictation without cutting ordinary spoken commands into pieces.
    private var splitDictation = false
    var language = "ru-RU"
    var allowAppleService = false
    var rapid = false
    private var endpoint = Endpoint()

    private let engine = AVAudioEngine()
    private let decodeQueue = DispatchQueue(label: "vision.voice.offline", qos: .userInitiated)
    private let decoder = MicrophoneDecoder()
    // Install and remove the reference in order with queued mic buffers.
    var playbackEcho: PlaybackEcho? {
        didSet {
            oldValue?.listen(false)
            playbackEcho?.listen(listening && !dictating)
            decodeQueue.async { [decoder, reference = playbackEcho] in decoder.playbackEcho = reference }
        }
    }
    private var lastOfflineRate: Double?
    private var recognition: SFSpeechRecognitionTask?
    private var audio: SFSpeechAudioBufferRecognitionRequest?
    private var recognizer: SFSpeechRecognizer?
    private var installed = false
    private var generation = 0
    private var playbackPause: Int?
    private var silence: Timer?
    private var idle: Timer?
    private var phrase = ""
    private(set) var listening = false
    private(set) var requested = false
    private(set) var activation = VoiceActivation.disabled
    private var wakeDeadline: TimeInterval?
    var supportsActivation: Bool { language == "ru-RU" && OfflineSpeech.available(language) }

    static var microphoneAccess: String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return "есть"
        case .notDetermined: return "ещё не запрашивался"
        default: return "не выдан"
        }
    }

    static func isStop(_ phrase: String) -> Bool {
        let words = phrase.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return ["стоп", "остановись", "останови выполнение", "отмени задачу", "stop", "stop now", "cancel task"].contains(words)
    }

    func startDictation() {
        guard !dictating else { return }
        guard OfflineSpeech.available(language) else {
            onProblem("Для субтитров с микрофона выберите русский или английский с локальной моделью.")
            return
        }
        if activation != .disabled { stop() }
        // Keep the tap running when switching from a spoken command. Do
        // not lose the words immediately after the command or send them on.
        dictating = true
        playbackEcho?.listen(false)
        decodeQueue.async { [weak self] in self?.splitDictation = true }
        if !requested { start() }
    }

    // Route before stop-word detection, previews or submission to Codex.
    // The dictation microphone is a text source, never a command channel.
    func receiveOffline(_ update: SpeechStream.Update) {
        guard activation != .waiting else { return }
        if dictating {
            onDictation(update)
        } else if Self.isStop(update.text) {
            stop()
            onStop()
        } else {
            let local = SpokenPanelCommands.correct(update.text, language: language)
            let text = SpokenAppNames.correct(local, language: language, preview: phrase)
            phrase = update.complete ? "" : text
            if update.complete && !text.isEmpty { onPhrase(text) }
            else { onText(text) }
        }
    }

    // Only an explicit user gesture or local command may start audio input.
    // A saved choice of mode never starts capture by itself.
    func startVoiceActivation(waiting: Bool = true) {
        guard supportsActivation, !dictating, !requested || listening else { return }
        activation = waiting ? .waiting : .active
        if requested { restartLocalInput() }
        else { start() }
    }

    @discardableResult
    func pauseForActivation() -> Bool {
        guard activation == .active, listening, !dictating else { return false }
        activation = .waiting
        restartLocalInput()
        return true
    }

    func enteredLive() {
        if activation == .waiting && listening { resetIdle(generation) }
    }

    // Nothing heard while a native consent prompt is open may become a
    // command. Retain the current local microphone choice through the prompt.
    // Stop, hide, sleep and a new session all invalidate this token.
    func pauseForPlaybackConsent() {
        guard requested else { return }
        guard listening, !dictating, OfflineSpeech.available(language) else { stop(); return }
        endSegment()
        listening = false
        playbackPause = generation
        onPreparing()
    }

    func finishPlaybackConsent() {
        guard playbackPause == generation, requested, !listening else { return }
        playbackPause = nil
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { stop(); return }
        startOffline(generation)
    }

    private func receiveActivation(_ event: VoiceActivation.Event, token: Int) {
        guard generation == token, requested, listening, activation == .waiting else { return }
        let permitted = wakeDeadline.map { ProcessInfo.processInfo.systemUptime < $0 } ?? liveActive()
        guard event == .resume, permitted else { stop(); return }
        activation = .active
        restartLocalInput()
    }

    // Discard queued audio and the previous recognizer on both transitions.
    // No words captured during standby can become a command after waking.
    private func restartLocalInput() {
        endSegment()
        listening = false
        onPreparing()
        guard supportsActivation, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            fail("Для голосового включения нужны доступ к микрофону и русский язык на Mac.")
            return
        }
        startOffline(generation)
    }

    func prepare() {
        guard rapid, !requested, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        prepareOffline()
    }

    private func prepareOffline() {
        let selected = language, rate = lastOfflineRate
        guard OfflineSpeech.available(selected) else { return }
        decodeQueue.async { [decoder] in
            // A failed warm-up is retried and reported on a real request.
            try? decoder.prepare(language: selected, rate: rate)
        }
    }

    func start() {
        guard !requested else { return }
        requested = true
        generation += 1
        let token = generation
        onPreparing()
        let access = AVCaptureDevice.authorizationStatus(for: .audio)
        if access == .authorized {
            beginAuthorized(token)
            return
        }
        if rapid && access == .notDetermined { prepareOffline() }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self, self.generation == token else { return }
                guard granted else { self.fail("Разрешите микрофон для Codex Vision в настройках конфиденциальности macOS."); return }
                self.beginAuthorized(token)
            }
        }
    }

    private func beginAuthorized(_ token: Int) {
        if OfflineSpeech.available(language) {
            startOffline(token)
            return
        }
        guard activation == .disabled else {
            fail("Голосовое включение доступно только с локальным распознаванием.")
            return
        }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self = self, self.generation == token else { return }
                guard status == .authorized else { self.fail("Разрешите распознавание речи в настройках конфиденциальности macOS."); return }
                self.begin()
            }
        }
    }

    private func startOffline(_ token: Int) {
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate >= 16000, format.commonFormat == .pcmFormatFloat32 else {
            fail("Выберите микрофон с частотой от 16 кГц в настройках звука.")
            return
        }
        let selected = language, fast = rapid
        decoder.select(token)
        decodeQueue.async { [weak self, decoder] in
            do {
                guard let stream = try decoder.stream(token, language: selected, rate: format.sampleRate,
                                                      rapid: fast) else { return }
                DispatchQueue.main.async {
                    guard let self = self, self.generation == token, self.requested else { return }
                    self.startMicrophone(node, format: format, token: token, stream: stream, request: nil)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self = self, self.generation == token else { return }
                    self.fail("Не удалось запустить локальное распознавание. Проверьте сборку и микрофон.")
                }
            }
        }
    }

    private func begin() {
        guard requested else { return }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)), recognizer.isAvailable else {
            fail("Распознавание речи сейчас недоступно. Проверьте язык и диктовку macOS.")
            return
        }
        guard recognizer.supportsOnDeviceRecognition || allowAppleService else {
            fail("Для этого языка нет локального распознавания. Выберите другой язык или разрешите сервис Apple в меню панели.")
            return
        }
        self.recognizer = recognizer
        endpoint = Endpoint(fast: rapid)
        generation += 1
        let token = generation
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = !allowAppleService
        request.taskHint = .dictation
        if language == "ru-RU" { request.contextualStrings = SpokenAppNames.hints }
        audio = request
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            fail("Не найден микрофон. Проверьте устройство ввода звука.")
            return
        }
        startMicrophone(node, format: format, token: token, stream: nil, request: request)
        guard listening, generation == token else { return }
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self = self, self.generation == token else { return }
                if let result = result {
                    let raw = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    let text = SpokenAppNames.correct(raw, language: self.language)
                    if Self.isStop(text) {
                        self.stop()
                        self.onStop()
                        return
                    }
                    if !text.isEmpty, text != self.phrase {
                        self.phrase = text
                        self.onText(text)
                        self.endpoint.changed = ProcessInfo.processInfo.systemUptime
                        if self.silence?.isValid != true {
                            self.silence = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] timer in
                                guard let self = self, self.generation == token else { timer.invalidate(); return }
                                if self.endpoint.ready(ProcessInfo.processInfo.systemUptime,
                                                       shortQuery: CommandPause.shortQuery(self.phrase)) { self.finishPhrase() }
                            }
                        }
                    }
                    if result.isFinal && !text.isEmpty { self.finishPhrase(); return }
                }
                if error != nil { self.fail("Не удалось распознать речь. Проверьте диктовку и язык в меню.") }
            }
        }
    }

    static func level(_ samples: UnsafePointer<Float>, count: Int) -> CGFloat {
        var sum: Float = 0
        for i in stride(from: 0, to: count, by: 4) { sum += samples[i] * samples[i] }
        return min(1, CGFloat(sqrt(sum / Float(max(1, count / 4)))) * 11)
    }

    private func startMicrophone(_ node: AVAudioInputNode, format: AVAudioFormat, token: Int,
                                 stream: SpeechStream?, request: SFSpeechAudioBufferRecognitionRequest?) {
        let queue = decodeQueue
        let waiting = activation == .waiting
        let slots = DispatchSemaphore(value: 32)
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            request?.append(buffer)
            guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            let count = Int(buffer.frameLength)
            let level = Self.level(samples, count: count)
            if !waiting {
                DispatchQueue.main.async {
                    guard let self = self, self.generation == token else { return }
                    self.endpoint.sample(level, now: ProcessInfo.processInfo.systemUptime)
                    self.onLevel(level)
                }
            }
            guard let stream = stream else { return }
            guard slots.wait(timeout: .now()) == .success else {
                DispatchQueue.main.async {
                    guard let self = self, self.generation == token else { return }
                    self.fail("Не успеваю распознавать звук. Повторите команду.")
                }
                return
            }
            let pcm = SpeechStream.samples(samples, count: count)
            queue.async { [weak self] in
                defer { slots.signal() }
                do {
                    guard let self = self,
                          let update = try self.decoder.process(token, stream: stream, pcm: pcm, level: level,
                                                               dictating: self.splitDictation) else { return }
                    if waiting {
                        if let event = VoiceActivation.event(update) {
                            DispatchQueue.main.async { [weak self] in self?.receiveActivation(event, token: token) }
                        }
                        return
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, self.generation == token else { return }
                        if update.complete || self.dictating { self.resetIdle(token) }
                        self.receiveOffline(update)
                    }
                } catch {
                    DispatchQueue.main.async {
                        guard let self = self, self.generation == token else { return }
                        self.fail("Локальная диктовка прервалась. Включите микрофон снова.")
                    }
                }
            }
        }
        installed = true
        do {
            engine.prepare()
            try engine.start()
        } catch {
            fail("Не удалось открыть микрофон. Проверьте доступ и устройство ввода.")
            return
        }
        listening = true
        playbackEcho?.listen(stream != nil && !dictating)
        if stream != nil { lastOfflineRate = format.sampleRate }
        onListening(true)
        resetIdle(token)
    }

    private func resetIdle(_ token: Int) {
        idle?.invalidate()
        idle = nil
        wakeDeadline = nil
        let waiting = activation == .waiting
        // A visible LIVE session is stopped on hide, sleep and screen loss.
        // In that session the user may return to a long task at any time.
        guard let timeout = activation.idleLimit(live: liveActive()) else { return }
        wakeDeadline = waiting ? ProcessInfo.processInfo.systemUptime + timeout : nil
        let timer = Timer(timeInterval: timeout, repeats: false) { [weak self] _ in
            guard let self = self, self.generation == token else { return }
            if self.pauseForActivation() { return }
            self.stop()
            self.onProblem(waiting ? "Ожидание завершено. Микрофон выключен." : "Микрофон выключен после паузы.")
        }
        idle = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finishPhrase() {
        let text = phrase
        guard !text.isEmpty else { return }
        endSegment()
        let token = generation
        onPhrase(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self = self, self.requested, self.generation == token else { return }
            self.begin()
        }
    }

    private func endSegment() {
        playbackEcho?.listen(false)
        generation += 1
        decoder.select(nil)
        idle?.invalidate()
        wakeDeadline = nil
        silence?.invalidate()
        if installed {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            installed = false
        }
        audio?.endAudio()
        recognition?.cancel()
        recognition = nil
        audio = nil
        recognizer = nil
        phrase = ""
        onLevel(0)
    }

    func stop() {
        let warm = listening && lastOfflineRate != nil
        playbackPause = nil
        activation = .disabled
        requested = false
        endSegment()
        listening = false
        if dictating {
            dictating = false
            decodeQueue.async { [weak self] in self?.splitDictation = false }
            onDictationEnd()
        }
        onListening(false)
        if warm { prepare() }
    }

    private func fail(_ message: String) {
        stop()
        onProblem(message)
    }
}
