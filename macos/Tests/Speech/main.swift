// Feed synthesized speech through the panel's real streaming decoder.
// This executable never requests permission or opens an audio input device.
import AVFoundation
import Foundation

let contents = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let samples = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
guard OfflineSpeech.available("ru-RU", contents: contents) else { fatalError("offline model missing") }
let model = try OfflineSpeech(contents: contents)
let voice = Voice()
var stream: SpeechStream?
var rate = 0.0
var phrases = [String]()
var standbyEvents = [VoiceActivation.Event]()
var preview = ""
voice.onText = { preview = $0 }
voice.onPhrase = { phrases.append($0) }
voice.onStop = { phrases.append("стоп") }

for name in ["center", "button", "scroll", "stop", "figma", "figma-slow", "figma-more", "film", "subtitles",
             "mic-toggle", "mic-on", "mic-off", "mic-full-stop", "mic-mention"] {
    let source = try AVAudioFile(forReading: samples.appendingPathComponent(name + ".aiff"))
    if stream == nil {
        rate = source.processingFormat.sampleRate
        stream = try model.stream(rate: rate, rapid: true)
    }
    guard source.processingFormat.sampleRate == rate else { fatalError("sample rate changed") }
    let buf = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 1024)!
    let started = ProcessInfo.processInfo.systemUptime
    func feed(_ pcm: [Int16], level: CGFloat) throws {
        if let update = try stream!.process(pcm, level: level, command: true) {
            if let event = VoiceActivation.event(update) { standbyEvents.append(event) }
            voice.receiveOffline(update)
        }
    }
    while source.framePosition < source.length {
        try source.read(into: buf)
        guard let input = buf.floatChannelData?[0], buf.frameLength > 0 else { break }
        let count = Int(buf.frameLength)
        try feed(SpeechStream.samples(input, count: count), level: Voice.level(input, count: count))
    }
    for _ in 0...Int(rate / 1024) {
        try feed([Int16](repeating: 0, count: 1024), level: 0)
    }
    let seconds = ProcessInfo.processInfo.systemUptime - started
    print("\(name), \(Double(source.length)/rate)s audio in \(seconds)s, \(phrases.last ?? "empty")")
}
guard phrases.count == 14, phrases[0].hasPrefix("покажи центр"), phrases[0].hasSuffix("окна"),
      phrases[1] == "покажи кнопку поиск", phrases[2] == "прокрути вниз",
      phrases[3] == "стоп", phrases[4] == "перейди на Figma", phrases[5] == phrases[4],
      phrases[6].hasPrefix("перейди на Figma "), phrases[6].hasSuffix("покажи слои"),
      phrases[7] == "перейди к фильму", phrases[8] == "добавь субтитры к фильму",
      MicrophoneCommand.parse(phrases[9]) == .toggle,
      MicrophoneCommand.parse(phrases[10]) == .enable,
      MicrophoneCommand.parse(phrases[11]) == .disable,
      MicrophoneCommand.parse(phrases[12]) == .fullStop, MicrophoneCommand.parse(phrases[13]) == nil,
      standbyEvents == [.stop, .resume, .stop]
else { fputs("Unexpected speech decoding \(phrases)\n", stderr); exit(1) }

func checkCommand(_ input: String, _ expected: String) {
    let before = phrases.count
    voice.receiveOffline(.init(text: input, complete: false))
    guard preview == expected, phrases.count == before else { fatalError("Bad preview for \(input): \(preview)") }
    voice.receiveOffline(.init(text: input, complete: true))
    guard phrases.count == before + 1, phrases.last == expected else { fatalError("Bad command for \(input)") }
}
checkCommand("об виде кнопку поиск", "обведи кнопку поиск")
checkCommand("почерк не кнопку поиск", "подчеркни кнопку поиск")
checkCommand("сделай текст ответ жёлтым", "сделай текст ответа жёлтым")
checkCommand("убери последние рисунок", "убери последний рисунок")
checkCommand("покажи центра этого окна", "покажи центр этого окна")
checkCommand("какие об на открыты", "какие окна открыты")
checkCommand("переключись на диска рд", "переключись на Discord")
checkCommand("перейди в телеграмм", "перейди в Telegram")
checkCommand("открой фотошоп и покажи слои", "открой Photoshop и покажи слои")
checkCommand("сброс цвета ответов", "сбрось цвета ответов")
checkCommand("об виде кнопку поиск и отправь", "об виде кнопку поиск и отправь")
checkCommand("введи сделай текст ответ жёлтым", "введи сделай текст ответ жёлтым")
checkCommand("Перейди на Фильму", "Перейди на Figma")
checkCommand("Открой фильму, пожалуйста!", "Открой Figma, пожалуйста!")
checkCommand("Переключись на окно фильмы", "Переключись на окно Figma")
checkCommand("Можешь перейти в Фигму?", "Можешь перейти в Figma?")
checkCommand("зайди в приложение фильма", "зайди в приложение Figma")
checkCommand("давай вернёмся фигу", "давай вернёмся Figma")
checkCommand("перейди на фиг мою покажи слои", "перейди на Figma покажи слои")
checkCommand("перейди на визуал студио код", "перейди на VS Code")
voice.receiveOffline(.init(text: "перейди на фильму пожалуйста", complete: false))
voice.receiveOffline(.init(text: "перейди на мы пожалуйста", complete: true))
guard phrases.last == "перейди на Figma пожалуйста" else { fatalError("Lost application at endpoint") }
voice.receiveOffline(.init(text: "перейди на мы пожалуйста", complete: true))
guard phrases.last == "перейди на мы пожалуйста" else { fatalError("Leaked previous app into a new request") }
voice.receiveOffline(.init(text: "перейди на фильму", complete: false))
voice.receiveOffline(.init(text: "перейди на фильм", complete: true))
guard phrases.last == "перейди на фильм" else { fatalError("Ignored movie correction") }
for literal in ["перейди к фильму", "перейди на фильм", "открой фильм", "покажи фильмы",
                "напечатай перейди в телеграм", "не переходи в дискорд", "перейди на вкладку телеграмм",
                "переключись на диска рд и нажми", "покажи телеграмму", "открой диска рт", "нажми этап",
                "привет какие об на открыты", "набери покажи центра окна", "про груди вниз два раза",
                "перейди на вкладку фильмы", "перейди на вкладку с фильмом", "перейди на страницу фильма",
                "покажи окно фильма", "открой окно фильма", "найди фильму замену", "покажи фигу",
                "переключись на окно фильма", "перейди на фильмы покажи субтитры", "вредина фильмы",
                "добавь субтитры к фильму", "продолжай перевод по фильму", "открой «Фильму»",
                "напечатай перейди на фильму", "не переходи на фильму", "перейди на фильму.ру",
                "перейди на фирму", "перейди на Figma", "перейди на фильмус"] {
    checkCommand(literal, literal)
}
voice.language = "en-US"
checkCommand("перейди на фильму", "перейди на фильму")
print("Russian offline speech fixture passed")

// Exercise the exact restart path without opening an input device. A stale
// buffer must be skipped before it reaches Vosk, even if a new tap is active.
func testMicrophoneRestarts() throws {
    let decoder = MicrophoneDecoder()
    var previous: SpeechStream?
    let names = ["screen-query", "button", "center", "screen-query", "page-twice", "tab-three",
                 "mic-on", "mic-off", "mic-on"]
    for (index, name) in names.enumerated() {
        let token = index + 1
        let source = try AVAudioFile(forReading: samples.appendingPathComponent(name + ".aiff"))
        let format = source.processingFormat
        if index > 0 {
            // A changed device rate must discard an incompatible warm stream.
            let rate = index == 2 ? 48000 : format.sampleRate
            try decoder.prepare(language: "ru-RU", rate: rate, contents: contents)
        }
        let start = ProcessInfo.processInfo.systemUptime
        decoder.select(token)
        try decoder.prepare(language: "invalid", rate: 0, contents: contents)
        if let old = previous {
            // Invalid PCM would throw if a queued job reached the old decoder.
            for _ in 0..<32 {
                if try decoder.process(token - 1, stream: old, pcm: [], level: 1, dictating: false) != nil {
                    fatalError("accepted stale audio")
                }
            }
        }
        guard let current = try decoder.stream(token, language: "ru-RU", rate: format.sampleRate,
                                               rapid: true, contents: contents), current !== previous else {
            fatalError("missing clean microphone stream")
        }
        let ready = ProcessInfo.processInfo.systemUptime
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
        var completed = [String]()
        func feed(_ pcm: [Int16], _ level: CGFloat) throws {
            if let result = try decoder.process(token, stream: current, pcm: pcm, level: level, dictating: false),
               result.complete && !result.text.isEmpty { completed.append(result.text) }
        }
        while source.framePosition < source.length {
            try source.read(into: buffer)
            let count = Int(buffer.frameLength)
            guard let samples = buffer.floatChannelData?[0], count > 0 else { break }
            try feed(SpeechStream.samples(samples, count: count), Voice.level(samples, count: count))
        }
        for _ in 0...Int(format.sampleRate / 1024) { try feed([Int16](repeating: 0, count: 1024), 0) }
        let decoded = ProcessInfo.processInfo.systemUptime
        guard completed.count == 1,
              (name == "screen-query" && completed[0] == "что на экране") ||
              (name == "button" && completed[0] == "покажи кнопку поиск") ||
              (name == "page-twice" && completed[0] == "прокрути страницу вниз два раза") ||
              (name == "tab-three" && completed[0] == "нажми клавишу табуляции три раза") ||
              (name == "mic-on" && VoiceActivation.event(.init(text: completed[0], complete: true)) == .resume) ||
              (name == "mic-off" && MicrophoneCommand.parse(completed[0]) == .disable) ||
              (name == "center" && completed[0].hasPrefix("покажи центр") && completed[0].hasSuffix("окна")) else {
            fatalError("unexpected restart result \(completed)")
        }
        decoder.select(nil)
        if try decoder.stream(token, language: "invalid", rate: 0, rapid: true) != nil {
            fatalError("obsolete setup restarted the decoder")
        }
        previous = current
        print(String(format: "Microphone decoder %d, ready %.1f ms, decode %.1f ms",
                     token, (ready - start) * 1000, (decoded - ready) * 1000))
    }
}
try testMicrophoneRestarts()
