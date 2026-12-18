import Foundation

// Only explicit requests from the command field or command microphone enter
// this parser. It is never invoked by playback, dictation or a model response.
enum MediaRequest: Equatable {
    case startNotes, finishNotes, summarize, showNotes, check, sources, followupSources

    // Only the user's question can select the isolated audio reader. Merely
    // mentioning a video, a player or subtitles is not a request for speech.
    static func isSpeechQuestion(_ raw: String) -> Bool {
        guard raw.utf8.count <= 4096 else { return false }
        let text = raw.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
        if ["это правда", "он прав", "она права", "правда ли это", "это верно", "что ты слышишь",
            "что слышно", "what do you hear", "is that true"].contains(text) { return true }
        let start = ["что ", "о чем ", "про что ", "кто ", "какой ", "как ", "почему ", "зачем ",
                     "объясни ", "перескажи ", "переведи ", "повтори ", "расскажи ", "уточни ",
                     "what ", "why ", "who ", "how ", "explain ", "translate ", "summarize ", "repeat "]
        guard start.contains(where: text.hasPrefix) else { return false }
        return [" говорит", " говорил", " говорят", " сказал", " сказан", " произнес", " обсужда",
                " имел в виду", " имела в виду", " автор", " лектор", " спикер", " диктор",
                " в ролике", " в видео", " это видео", " это за речь", " услышал", " слышишь",
                " фраз", " по аудио", " расшифровк", " последние слова",
                " said", " say", " speaker", " lecture", " in the video", " last sentence",
                " last phrase", " transcript", " audio"].contains(where: text.contains)
    }

    static func parse(_ raw: String, listening: Bool) -> Self? {
        guard raw.utf8.count <= 400 else { return nil }
        var text = raw.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
        for extra in ["пожалуйста", "для меня", "мне", "прямо сейчас", "куда то"] {
            text = (" " + text + " ").replacingOccurrences(of: " " + extra + " ", with: " ")
                .trimmingCharacters(in: .whitespaces)
        }
        if ["останови заметки", "хватит делать заметки", "перестань делать заметки", "стоп заметки",
            "прекрати делать заметки", "закончи заметки", "заверши заметки", "сохрани заметки",
            "останови конспект", "сохрани конспект", "закончи конспект", "stop taking notes"].contains(text) {
            return .finishNotes
        }
        if ["покажи заметки", "покажи конспект", "покажи последние заметки"].contains(text) { return .showNotes }
        if let prefix = ["слушай звук компьютера", "слушай что говорят", "слушай видео", "слушай текст",
                         "слушай ролик", "слушай", "начни"].first(where: { text.hasPrefix($0 + " ") }) {
            text.removeFirst(prefix.count + 1)
            if text.hasPrefix("и ") { text.removeFirst(2) }
        }
        if ["делай заметки", "делай заметики", "делать заметки", "веди заметки", "вести заметки", "записывай заметки",
            "пиши заметки", "делай заметки по видео", "делай заметки с видео", "конспектируй",
            "конспектируй видео", "веди конспект", "вести конспект", "делай конспект", "делай конспект видео",
            "записывай главное", "записывай основные мысли", "take notes", "start taking notes"].contains(text) {
            return .startNotes
        }
        if ["сделай заметки по видео", "сделай заметку по видео", "сделай заметки по услышанному",
            "сделай конспект видео", "сделай конспект за последнюю минуту", "сделай заметки за последнюю минуту",
            "сделай заметку по последней минуте", "запиши что он сказал", "сохрани последнюю минуту в заметки"].contains(text)
            || (listening && ["сделай конспект", "сделай заметки", "сделай заметку"].contains(text)) { return .summarize }
        guard listening else { return nil }
        if ["дай ссылку", "покажи источник", "дай источник", "покажи источники",
            "дай ссылки", "оставь ссылку"].contains(text) {
            return .followupSources
        }
        var sources = false
        for ending in [" и дай ссылку", " и дай ссылки", " дай ссылку", " и оставь ссылку", " со ссылкой",
                       " со ссылками", " и покажи источники", " с источниками", " по источникам", " в интернете"] {
            if text.hasSuffix(ending) { text.removeLast(ending.count); sources = true; break }
        }
        // Ordinary questions belong in the ongoing Codex conversation.
        // Reserve the isolated audio-only check for explicit verification.
        if sources && ["это правда", "правда ли это", "это верно", "он прав"].contains(text) { return .sources }
        if ["проверь факты", "проверь факт", "проверь факты из видео",
            "проверь последнюю фразу", "проверь что сказал автор", "проверь что он сказал",
            "проверь слова автора", "проверь информацию из видео", "фактчек", "факт чек",
            "check the facts", "fact check"].contains(text) {
            return sources ? .sources : .check
        }
        return nil
    }
}

// One independent, ephemeral request. Both input and result use private
// pipes. There is no transcript in argv, the environment or a temp file.
final class MediaTask {
    enum Kind: String { case notes, check, sources, question }
    private var running: Process?

    func run(_ kind: Kind, transcript: PlaybackTranscript, question: String? = nil,
             app: URL = Bundle.main.bundleURL, cli: String? = Session.cli,
             completion: @escaping (String?) -> Void) {
        cancel()
        var payload = transcript.payload
        if kind == .question {
            guard let question, !question.isEmpty, question.utf8.count <= 4096 else { completion(nil); return }
            payload["question"] = question
        }
        guard let cli = cli, !transcript.lines.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: payload) else {
            completion(nil)
            return
        }
        let task = Process(), input = Pipe(), output = Pipe()
        task.executableURL = app.appendingPathComponent("Contents/Helpers/vision-session")
        task.arguments = ["--codex", cli, "--media", kind.rawValue]
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { completion(nil); return }
        running = task
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            try? input.fileHandleForWriting.write(contentsOf: data)
            try? input.fileHandleForWriting.close()
            let reply = output.fileHandleForReading.readDataToEndOfFile()
            let event = try? JSONDecoder().decode(Event.self, from: reply)
            DispatchQueue.main.async {
                guard let self = self, self.running === task else { return }
                self.running = nil
                completion(event?.type == "answer" ? event?.text : nil)
            }
        }
    }

    func cancel() {
        if let task = running, task.isRunning { task.terminate() }
        running = nil
    }
    deinit { cancel() }
}
