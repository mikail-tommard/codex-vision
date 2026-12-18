import AppKit
import AVFoundation

func check(_ condition: @autoclosure () -> Bool, _ why: String) {
    if !condition() { fputs("FAIL: \(why)\n", stderr); exit(1) }
}
func spin(_ seconds: TimeInterval, until condition: () -> Bool) -> Bool {
    let limit = Date().addingTimeInterval(seconds)
    while Date() < limit {
        if condition() { return true }
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    return condition()
}

let args = CommandLine.arguments
if args.count == 3 && args[1] == "--player" {
    // A non-activating fixture app identified by its exact PID. Only this
    // process is included in the test stream. Play at reduced volume.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let window = NSPanel(contentRect: NSRect(x: 12, y: 120, width: 40, height: 40),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    window.ignoresMouseEvents = true
    window.backgroundColor = .systemBlue
    window.title = "Vision audio test"
    window.orderFrontRegardless()
    let player = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: args[2]))
    player.volume = 0.18
    check(player.prepareToPlay(), "prepare player")
    let started = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        if readLine() == "play" { started.signal() }
    }
    check(spin(20, until: { started.wait(timeout: .now()) == .success || player.isPlaying }), "no signal")
    check(player.play(), "test playback")
    _ = spin(12) { !player.isPlaying }
    _ = spin(3) { false }
    exit(0)
}

check(args.count == 3, "expected bundle contents and synthetic sample folder")
let contents = URL(fileURLWithPath: args[1], isDirectory: true)
let samples = URL(fileURLWithPath: args[2], isDirectory: true)
var captions = PlaybackTranscript(language: "ru-RU")
captions.append("текст", complete: false, now: 1)
captions.append("текст из видео", complete: false, now: 2)
captions.append("текст из видео", complete: true, now: 3)
captions.append("стоп", complete: true, now: 5)
check(captions.lines.count == 2 && captions.lines.first?.id == 1, "partial phrase duplicated")
check(captions.readable == "текст из видео\nстоп", "lost a word that sounds like a command")
captions.expire(now: 64)
check(captions.readable == "стоп", "expired line retained")
captions.expire(now: 65)
check(captions.lines.isEmpty, "expired transcription")
for n in 1...400 {
    captions.append(String(repeating: "я", count: n), complete: true, now: 66)
}
check(captions.lines.count <= 40 && captions.readable.utf8.count < 6500, "oversized history")

let languages = ["ru-RU", "en-US"]
let commands: [String: CaptionRequest] = [
    "captions": .show, "subtitles": CaptionRequest(.show, .video), "dictate": CaptionRequest(.microphone),
    "place": CaptionRequest(.move, .bottomRight), "combined": CaptionRequest(.microphone, .bottomRight),
    "translate": CaptionRequest(.translate(.toRussian)), "quiet": .hide,
    "translate-all": CaptionRequest(.translate(.toRussian), .nearVideo, videoText: true),
    "translate-speech": CaptionRequest(.translate(.toRussian), .nearVideo),
    "translate-here": CaptionRequest(.move, .cursor),
    "translate-move": CaptionRequest(.move, target: .offset(0, -30)),
    "translate-labels": CaptionRequest(.translate(.toRussian), .nearVideo, videoText: true)
]
let mediaCommands: [String: MediaRequest] = ["notes": .startNotes, "finish": .finishNotes]
var generated = PlaybackTranscript(language: "en-US")
for sample in languages + commands.keys.sorted() + mediaCommands.keys.sorted() + ["check"] {
    let command = commands[sample] != nil || mediaCommands[sample] != nil || sample == "check"
    let language = command ? "ru-RU" : sample
    let model = try OfflineSpeech(language: language, contents: contents)
    let source = try AVAudioFile(forReading: samples.appendingPathComponent(sample + ".aiff"))
    let stream = try model.stream(rate: source.processingFormat.sampleRate, rapid: command)
    if sample.hasPrefix("translate-") { try stream.primeMicrophone() }
    let chunk = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 1024)!
    var recognized = ""
    func accept(_ pcm: [Int16], _ level: CGFloat) throws {
        if let result = try stream.process(pcm, level: level, segmentLimit: 12, command: sample.hasPrefix("translate-")), result.complete {
            recognized += " " + result.text
            if language == "en-US" {
                generated.append(result.text, complete: true, now: ProcessInfo.processInfo.systemUptime)
            }
        }
    }
    while source.framePosition < source.length {
        try source.read(into: chunk)
        guard let data = chunk.floatChannelData?[0], chunk.frameLength > 0 else { break }
        let count = Int(chunk.frameLength)
        try accept(SpeechStream.samples(data, count: count), Voice.level(data, count: count))
    }
    for _ in 0...Int(source.processingFormat.sampleRate / 1024) {
        try accept([Int16](repeating: 0, count: 1024), 0)
    }
    if sample == "check" {
        check(recognized.contains("это правда") && MediaRequest.parse(recognized, listening: true) == nil &&
              CaptionRequest.parse(recognized, listening: true) == nil, "conversational question was intercepted")
        print("Spoken question routed to the Codex conversation")
        continue
    }
    if let expected = mediaCommands[sample] {
        check(MediaRequest.parse(recognized, listening: true) == expected, "media command misheard: \(recognized)")
        print("Locally routed audio command: \(sample)")
        continue
    }
    if let expected = commands[sample] {
        check(CommandIntent(recognized, listening: true, spoken: true).captions == expected, "caption command misheard: \(recognized)")
        print("Locally routed spoken command: \(sample)")
        continue
    }
    check(recognized.contains(language == "ru-RU" ? "погода" : "weather"), "offline \(language): \(recognized)")
    print("Offline \(language) passed")
}
let translator = LiveTranslation(contents: contents)
let canTranslate = translator.available(.toRussian) && translator.available(.toEnglish)
if canTranslate {
    translator.onFailure = { check(false, "local translator failed") }
    for pair in VideoTranslation.allCases {
        var source = PlaybackTranscript(language: pair.source)
        var output = PlaybackTranscript(language: pair.target)
        var updates = 0
        translator.onChange = { output = translator.render(source); updates += 1 }
        translator.start(pair)
        let phrase = pair == .toRussian ? "the weather is beautiful today" : "сегодня хорошая погода"
        let word = pair == .toRussian ? "погод" : "today"
        source.append("today", complete: false, now: 1)
        _ = translator.render(source)
        source.append(phrase, complete: false, now: 2)
        _ = translator.render(source)
        check(spin(12) { updates >= 2 } && output.lines.isEmpty, "unconfirmed first guess on screen")
        let preview = translator.render(source, preview: true)
        check(preview.lines.last?.draft == true && !preview.readable.isEmpty, "missing early optional translation")
        for i in 1...40 {
            source.append(phrase + " " + String(i), complete: false, now: 3)
            _ = translator.render(source)
        }
        source.append(phrase, complete: true, now: 4)
        output = translator.render(source)
        check(spin(8) { output.lines.last?.draft == false && output.lines.count == 1 &&
            !output.readable.contains(where: { $0.isNumber }) &&
            (output.readable.lowercased().contains(word) || (pair == .toEnglish && output.readable.lowercased().contains("weather")))
        }, "stale translated draft")
        check(source.readable == phrase && output.language == pair.target, "changed original transcript")
        print("Offline \(pair.rawValue) revision: \(output.readable)")
        var labels = [String]()
        translator.onLabel = { original, translation in
            check(output.lines.count == 7 && !output.lines.contains(where: \.draft), "OCR delayed speech")
            check(original == "Good morning" && translation.lowercased().contains("утро"), "wrong video label")
            labels.append(original)
        }
        translator.setLabels(["Stale frame"])
        translator.setLabels(["Good morning", "Good morning"])
        for i in 1...6 { source.append(phrase, complete: true, now: Double(4+i)) }
        output = translator.render(source)
        check(spin(12) { output.lines.map(\.id) == Array(1...7) && !output.lines.contains(where: \.draft) },
              "dropped lines in a burst")
        if pair == .toRussian { check(spin(8) { labels == ["Good morning"] }, "video label was not translated") }
        else { check(labels.isEmpty, "OCR sent to wrong translator") }
        translator.onLabel = { _, _ in }
        source.expire(now: 71)
        check(translator.render(source).lines.isEmpty, "expired translation")
        translator.stop()
        translator.onChange = {}
    }
}
// Use only the synthetic file, not live audio. The private Go helper uses
// two synthetic monitors and no local configuration in --mock mode.
if let cli = ProcessInfo.processInfo.environment["CODEX_VISION_PLAYBACK_TEST_CLI"], !cli.isEmpty {
    let session = Session(appURL: contents.deletingLastPathComponent(), executable: cli)
    var answer = ""
    var deliveredFrame = false
    var done = false
    session.receive = { event in
        switch event.type {
        case "ready": session.startLive()
        case "live_ready":
            session.submit("Переведи на русский только последнюю реплику из звука компьютера. Ответь одной фразой. Не используй инструменты.",
                speed: "fast", feed: false, quick: false, model: "", priority: false,
                scope: "desktop", live: true, audio: generated)
        case "frame": deliveredFrame = true
        case "answer": answer = event.text ?? ""
        case "done":
            check(deliveredFrame && answer.lowercased().contains("погод"), "translation missing")
            print("Synthetic two-screen translation passed: \(answer)")
            session.stop()
        case "live_stopped": done = true
        case "warning", "error", "fatal", "offline": check(false, event.text ?? event.type)
        default: break
        }
    }
    check(session.start(guide: true, mock: true), "start synthetic model session")
    check(spin(75) { done }, "model timeout")
    session.close()
}
// Opt-in real Codex intent test. Only generated speech and synthetic screens
// reach the provider. Use a fixture rectangle, never the active application.
if let cli = ProcessInfo.processInfo.environment["CODEX_VISION_CAPTION_TEST_CLI"], !cli.isEmpty {
    check(canTranslate, "needs --offline-translation")
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let session = Session(appURL: contents.deletingLastPathComponent(), executable: cli)
    let strip = SubtitleStrip()
    strip.alphaValue = 0
    let player = NSRect(x: 80, y: 180, width: 720, height: 405)
    let placement = SubtitleAnchor(position: .overVideo, screen: NSRect(x: 0, y: 0, width: 1024, height: 768),
                                   pointer: .zero, player: player)
    let state = CaptionState(revision: 17, listening: true, visible: false, language: "en-US",
                             pair: nil, position: .panel, english: true, russian: true, toRussian: true, toEnglish: true)
    var step = 0, changed = false, answer = ""
    func submit(_ text: String) {
        check(CaptionRequest.parse(text, listening: true) == nil && MediaRequest.parse(text, listening: true) == nil,
              "test phrase unexpectedly became a shortcut")
        session.submit(text, speed: "rapid", feed: false, quick: true, model: "", priority: false,
                       scope: "desktop", live: true, audio: generated, panel: state)
    }
    func render() {
        let output = translator.render(generated)
        strip.update(output, source: .translation(.toRussian), placement: placement, avoiding: .zero)
    }
    translator.onChange = render
    session.receive = { event in
        switch event.type {
        case "ready": session.startLive()
        case "live_ready": submit("Ты умеешь непрерывно выводить перевод поверх видео? Пока просто объясни, ничего не включай.")
        case "caption_request":
            check(step == 1 && !changed && event.revision == state.revision, "unexpected tool activation")
            guard let id = event.id, let mode = event.mode, let position = event.position,
                  let request = CaptionRequest.fromPanelTool(mode: mode, placement: position),
                  request == CaptionRequest(.translate(.toRussian), .overVideo),
                  state.decision(request, notes: false) == .apply else { check(false, "bad panel request"); return }
            translator.start(.toRussian)
            render()
            changed = true
            session.captionResult(id: id, result: "applied")
        case "answer": answer = event.text ?? ""
        case "done":
            if step == 0 {
                check(!answer.isEmpty && !changed && translator.pair == nil && !strip.isVisible, "capability inquiry ran a tool")
                print("Capability reply without activation: \(answer.prefix(240))")
                step = 1
                submit("Пока идёт ролик, прямо поверх самого видео пиши по-русски то, что они говорят по-английски. Начинай сейчас.")
            } else {
                check(changed, "Codex did not call the panel for live translation")
                step = 2
            }
        case "error", "warning", "fatal", "offline": check(false, event.text ?? event.type)
        default: break
        }
    }
    check(session.start(guide: true, mock: true), "caption intent session")
    check(spin(100) { step == 2 && strip.rendered.lowercased().contains("погод") }, "no translated text")
    check(player.contains(strip.frame), "subtitle not inside player")
    generated.append("We need to update the code.", complete: true, now: ProcessInfo.processInfo.systemUptime)
    render()
    check(spin(12) { strip.rendered.lowercased().contains("код") }, "translation stopped with model turn")
    print("Free-form request started local translation, confirmed over video after turn end")
    session.close()
    translator.onChange = {}
    translator.stop()
    strip.orderOut(nil)
}
guard ProcessInfo.processInfo.environment["CODEX_VISION_NATIVE_AUDIO_INTEGRATION"] == "1" else { exit(0) }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let capture = ComputerAudio()
let panel = VisionPanel()
panel.position = "right"
panel.live = .running
panel.show()
var problem = false
capture.onProblem = { fputs("Audio fixture error: \($0)\n", stderr); problem = true }
// Cancel while the decoder is loading. Its asynchronous callback must not
// reopen a stream or disturb the next generation.
capture.start(language: "ru-RU", contents: contents, onlyApplication: -1)
capture.stop()
check(capture.state == .off && capture.current == nil, "startup cancellation")
for sample in languages + (canTranslate ? ["en-continuous"] : []) {
    let translate = sample == "en-continuous"
    let language = translate ? "en-US" : sample
    let player = Process()
    player.executableURL = URL(fileURLWithPath: args[0])
    let path = samples.appendingPathComponent(language == "ru-RU" ? "continuous.aiff" : sample + ".aiff")
    let speech = try AVAudioFile(forReading: path)
    let duration = Double(speech.length) / speech.processingFormat.sampleRate
    player.arguments = ["--player", path.path]
    let input = Pipe()
    player.standardInput = input
    try player.run()
    defer {
        try? input.fileHandleForWriting.close()
        if player.isRunning { player.terminate() }
        player.waitUntilExit()
    }
    _ = spin(0.6) { false }
    var started: TimeInterval = 0
    var partials = [TimeInterval]()
    var firstShown: TimeInterval?
    var last = ""
    var shown = [String]()
    var lastAccepted = [Int: String]()
    capture.onState = { state in panel.playback = state }
    panel.videoPlacement.choose(translate ? .bottom : .panel)
    if translate { translator.start(.toRussian) }
    let refresh = {
        guard let source = capture.current else { return }
        let value = translate ? translator.render(source) : source
        if translate {
            for line in value.lines {
                check(line.text.hasPrefix(lastAccepted[line.id] ?? ""), "translation rewrote displayed words")
                lastAccepted[line.id] = line.text
            }
        }
        panel.showCaptions(value, source: translate ? .translation(.toRussian) : .media)
        let displayed = translate ? panel.strip?.rendered : panel.captionCard?.rendered
        let visible = translate ? panel.strip?.isVisible : panel.captionCard?.isVisible
        if started > 0, visible == true, let line = value.lines.last, !line.text.isEmpty,
           let text = displayed, !text.isEmpty, !text.hasPrefix("Жду"), firstShown == nil {
            firstShown = ProcessInfo.processInfo.systemUptime - started
        }
        if !translate, started > 0, visible == true,
           let line = value.lines.last, line.draft, !line.text.isEmpty, line.text != last,
           displayed?.contains(line.text) == true {
            last = line.text
            let elapsed = ProcessInfo.processInfo.systemUptime-started
            if elapsed < duration { partials.append(elapsed) }
        }
    }
    capture.onChange = refresh
    if translate { translator.onChange = refresh }
    capture.start(language: language, contents: contents, onlyApplication: player.processIdentifier)
    check(spin(14) { capture.state == .listening || problem } && !problem, "native start")
    print("Native \(language) stream ready")
    started = ProcessInfo.processInfo.systemUptime
    try input.fileHandleForWriting.write(contentsOf: Data("play\n".utf8))
    let matched = spin(duration + 10) {
        if translate {
            if let text = panel.strip?.rendered, panel.strip?.isVisible == true, text != shown.last {
                shown.append(text)
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                if elapsed < duration && !text.hasPrefix("Жду") { partials.append(elapsed) }
            }
            let joined = shown.joined(separator: " ").lowercased()
            return (joined.contains("погод") && joined.contains("вод") && joined.contains("приложен") && !partials.isEmpty) || problem
        }
        let enough = language != "ru-RU" || partials.count >= 4
        let keyword = language == "ru-RU" ? "погода" : "weather"
        return (enough && panel.captionCard?.rendered.contains(keyword) == true) || problem
    }
    print(String(format: "Native %@, %.2fs fixture, %d live updates while playing, first text at %.2fs",
                 translate ? "EN → RU" : language, duration, partials.count, firstShown ?? -1))
    if translate { print("Synthetic pages: \(shown)") }
    check(!problem && matched, "native \(language) captions missing during playback")
    translator.onChange = {}
    translator.stop()
    capture.stop()
    _ = spin(0.50) { false }
    check(capture.current == nil && capture.state == .off && panel.captionCard == nil && panel.strip == nil,
          "caption survived stop")
}
print("Computer audio fixture passed")
