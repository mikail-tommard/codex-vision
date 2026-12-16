import Foundation

enum CaptionPosition: String, CaseIterable {
    case panel = "Под панелью", video = "Под видео", overVideo = "Поверх видео", cursor = "У курсора"
    case topLeft = "Слева сверху", top = "Сверху", topRight = "Справа сверху"
    case left = "Слева", center = "По центру", right = "Справа"
    case bottomLeft = "Слева снизу", bottom = "Снизу", bottomRight = "Справа снизу"

    var followsPlayer: Bool { self == .video || self == .overVideo }
    var toolName: String {
        switch self {
        case .panel: return "panel"
        case .video: return "below_video"
        case .overVideo: return "over_video"
        case .cursor: return "cursor"
        case .topLeft: return "top_left"
        case .top: return "top"
        case .topRight: return "top_right"
        case .left: return "left"
        case .center: return "center"
        case .right: return "right"
        case .bottomLeft: return "bottom_left"
        case .bottom: return "bottom"
        case .bottomRight: return "bottom_right"
        }
    }

    // Longest phrases first so that "внизу справа" isn't parsed as "справа".
    private static let locations: [(String, CaptionPosition)] = {
        let phrases: [(CaptionPosition, [String])] = [
            (.panel, ["под панелью", "под строкой ввода"]),
            (.video, ["под видео", "под этим видео", "под роликом", "под плеером", "below the video", "under the video"]),
            (.overVideo, ["внизу видео", "на видео", "поверх видео", "поверх ролика", "на самом видео",
                          "поверх плеера", "поверх этого видео", "over the video", "on the video"]),
            (.cursor, ["у курсора", "под курсором", "возле курсора", "рядом с курсором",
                       "там где курсор", "там где мышка", "где курсор", "вот здесь", "вот тут", "сюда", "здесь", "at the cursor"]),
            (.topLeft, ["слева вверху", "сверху слева", "вверху слева", "в левом верхнем углу", "в верхнем левом углу", "в левый верхний угол", "top left"]),
            (.topRight, ["справа вверху", "сверху справа", "вверху справа", "в правом верхнем углу", "в верхнем правом углу", "в правый верхний угол", "top right"]),
            (.bottomLeft, ["слева внизу", "внизу слева", "снизу слева", "в левом нижнем углу", "в нижнем левом углу", "в левый нижний угол", "bottom left"]),
            (.bottomRight, ["справа внизу", "внизу справа", "снизу справа", "в правом нижнем углу", "в нижнем правом углу", "в правый нижний угол", "bottom right"]),
            (.top, ["вверху", "наверху", "наверх", "вверх", "сверху по центру", "вверху по центру", "at the top"]),
            (.bottom, ["внизу", "вниз", "снизу по центру", "внизу по центру", "at the bottom"]),
            (.left, ["слева по центру", "налево", "влево", "с левой стороны"]),
            (.right, ["справа по центру", "направо", "вправо", "с правой стороны"]),
            (.center, ["в центре", "посредине", "посередине", "по середине", "в центр"])
        ]
        return phrases.flatMap { place, words in
            (words + [place.rawValue.lowercased()]).map { ($0, place) }
        }.sorted { $0.0.count > $1.0.count }
    }()

    static func extract(_ text: inout String) -> Self? {
        var base = text
        if base.hasSuffix(" экрана") { base.removeLast(" экрана".count) }
        for (alias, position) in locations {
            if base.hasSuffix(" " + alias) {
                text = String(base.dropLast(alias.count + 1))
                return position
            }
            if base.hasPrefix(alias + " ") {
                text = String(base.dropFirst(alias.count + 1))
                if text.hasPrefix("экрана ") { text.removeFirst("экрана ".count) }
                return position
            }
        }
        return nil
    }
}

enum VideoTranslation: String, CaseIterable {
    case toRussian = "en_ru", toEnglish = "ru_en"
    var source: String { self == .toRussian ? "en-US" : "ru-RU" }
    var target: String { self == .toRussian ? "ru-RU" : "en-US" }
    var name: String { self == .toRussian ? "Английский → русский" : "Русский → английский" }
}

// Only the command box and the command microphone enter this parser.
// Captions from media or dictation are always treated as quoted text.
struct CaptionRequest: Equatable {
    enum Action: Equatable {
        case listen, show, hide, history, microphone, move, moveReply, original, translate(VideoTranslation)
    }
    let action: Action
    let position: CaptionPosition?
    init(_ action: Action, _ position: CaptionPosition? = nil) {
        self.action = action
        self.position = position
    }
    static let show = Self(.show)
    static let hide = Self(.hide)
    static let history = Self(.history)

    // The model can only select a native display action and placement.
    // It cannot supply any subtitle text, turn on a mic or choose a file.
    static func fromPanelTool(mode: String, placement: String) -> Self? {
        let place = CaptionPosition.allCases.first { $0.toolName == placement }
        guard place != nil || placement == "keep" else { return nil }
        switch mode {
        case "original": return Self(.show, place)
        case "translate_ru": return Self(.translate(.toRussian), place)
        case "translate_en": return Self(.translate(.toEnglish), place)
        case "move" where place != nil: return Self(.move, place)
        case "hide": return .hide
        default: return nil
        }
    }

    static func parse(_ raw: String, listening: Bool) -> Self? {
        guard raw.utf8.count <= 400 else { return nil }
        var text = raw.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
        for extra in ["пожалуйста", "прямо сейчас", "в реальном времени", "на экране", "на экран",
                      "без пауз", "сразу", "постоянно", "онлайн", "мне"] {
            text = (" " + text + " ").replacingOccurrences(of: " " + extra + " ", with: " ")
                .trimmingCharacters(in: .whitespaces)
        }
        // Common word-boundary errors in the small Russian speech model.
        text = text.replacingOccurrences(of: "тексту курсора", with: "текст у курсора")
        if text == "скрою текст" { text = "скрой текст" }
        if text == "переводе видео" { text = "переводи видео" }
        if text == "перенести субтитров права" { text = "перенеси субтитры вправо" }
        let position = CaptionPosition.extract(&text)
        if position != nil && text.hasSuffix(" и выводи") { text.removeLast(" и выводи".count) }
        if position != nil && text.hasSuffix(" субтитров") && !text.hasSuffix("перевод субтитров") {
            text = String(text.dropLast("субтитров".count)) + "субтитры"
        }
        if let position = position,
           ["выводи ответ", "выводи ответы", "покажи ответ", "показывай ответы", "перенеси ответ",
            "перемести ответ", "показывай ответ", "ответы"].contains(text) {
            return Self(.moveReply, position)
        }
        if !listening, let position = position, ["выводи текст", "показывай текст"].contains(text) {
            return Self(.move, position)
        }
        if let position = position,
           ["перемести субтитры", "перенеси субтитры", "передвинь субтитры", "поставь субтитры",
            "перенеси текст", "перемести текст", "перенеси перевод", "перемести перевод",
            "выводи", "выводить", "теперь выводи", "показывай",
            "перенеси", "перемести", "выводи дальше", "продолжай выводить"].contains(text) {
            return Self(.move, position)
        }
        if ["слушай", "слушай видео", "просто слушай", "слушай звук компьютера", "слушай без субтитров",
            "слушай видео без субтитров", "слушай но не показывай текст"].contains(text) {
            return Self(.listen)
        }
        if ["скрой субтитры", "выключи субтитры", "закрой субтитры", "убери субтитры", "не показывай текст",
            "выключи перевод", "останови перевод", "скрой перевод", "убери перевод", "скрой текст", "убери текст",
            "выключи живые субтитры", "скрой расшифровку", "перестань выводить текст",
            "не показывай субтитры", "hide captions", "hide subtitles"].contains(text) { return .hide }
        if ["покажи оригинал", "показывай оригинал",
            "субтитры без перевода", "верни оригинал"].contains(text) { return Self(.original, position) }
        if listening, ["покажи расшифровку", "открой расшифровку", "покажи весь текст",
                       "show transcript"].contains(text) { return .history }
        let verbs = ["выводи", "выведи", "покажи", "показывай", "пиши", "записывай", "напиши",
                     "печатай", "отображай", "отобрази", "транскрибируй", "выводить", "включи"]
        let verb = verbs.first(where: { text.hasPrefix($0 + " ") })
        let subject = verb.map { String(text.dropFirst($0.count + 1)) } ?? text
        if ["субтитры с микрофона", "субтитры для моей речи", "субтитры моей речи",
            "caption my speech", "transcribe my voice"].contains(subject) ||
           (verb != nil && ["что я говорю", "все что я говорю", "все что говорю", "все что я скажу",
              "все что я буду говорить", "то что я говорю", "все мои слова", "мою речь", "мой голос",
              "то что я диктую", "что я диктую", "все что я диктую", "то что я буду диктовать",
              "мою диктовку", "то что диктую", "все что диктую", "все что я продиктую",
              "текст с микрофона", "все что я говорю текстом"].contains(subject)) {
            return Self(.microphone, position)
        }
        var video = subject
        let english = video.hasSuffix(" на английский") || video.hasSuffix(" на английский язык") || video.hasSuffix(" на английском") || video.hasSuffix(" на английском языке")
        for ending in [" с английского на русский", " с русского на английский", " на русский язык", " на английский язык",
                       " на русском языке", " на английском языке", " на русский", " на английский", " на русском", " на английском"] {
            if video.hasSuffix(ending) { video.removeLast(ending.count); break }
        }
        if ["перевод видео", "перевод с видео", "перевод из видео", "перевод ролика", "перевод этого видео",
            "переводи видео", "переводи это видео", "переводи речь из видео", "переводи субтитры", "перевод субтитров",
            "субтитры с переводом", "переведенные субтитры", "translate the video", "translate video"].contains(video)
            || (video == "перевод" && (verb != nil || position != nil))
            || (listening && (video == "переводи" || video == "начни перевод"))
            || (video == "субтитры" && video != subject) {
            return Self(.translate(english ? .toEnglish : .toRussian), position)
        }
        if ["субтитры", "живые субтитры", "show live captions", "show captions", "show subtitles",
            "transcribe the video"].contains(subject) { return Self(.show, position) }
        guard verb != nil else { return nil }
        if ["текст с видео", "текст из видео", "текст видео",
            "текст с этого видео", "текст из этого видео", "текст из ролика", "текст с ролика",
            "весь текст с видео", "весь текст из видео", "расшифровку видео", "речь из видео",
            "что говорят в видео", "все что говорят в видео", "текст с аудио"].contains(subject) { return Self(.show, position) }
        if listening, ["слова", "текст", "расшифровку", "что он говорит", "все что он говорит",
                       "что говорят", "все что говорят", "все что слышишь"].contains(subject) { return Self(.show, position) }
        return nil
    }
}

// Capability snapshots contain no audio, caption text or window data.
// The app always rechecks local state when a model request arrives.
struct CaptionState {
    let revision: UInt64
    let listening, visible: Bool
    let language: String
    let pair: VideoTranslation?
    let position: CaptionPosition
    let english, russian, toRussian, toEnglish: Bool

    var mode: String {
        if !listening { return "audio_off" }
        if !visible { return "hidden" }
        guard let pair = pair else { return "original" }
        return pair == .toRussian ? "translate_ru" : "translate_en"
    }

    var payload: [String: Any] {
        ["revision": revision, "mode": mode, "video_language": language, "position": position.toolName,
         "english_speech": english, "russian_speech": russian,
         "english_to_russian": toRussian, "russian_to_english": toEnglish]
    }

    enum Decision: String { case apply, consent, switching, notes, unavailable, stale }
    func decision(_ request: CaptionRequest, notes: Bool) -> Decision {
        switch request.action {
        case .hide: return listening ? .apply : .stale
        case .move: return listening && visible && request.position != nil ? .apply : .stale
        case .show:
            guard language == "en-US" ? english : russian else { return .unavailable }
        case .translate(let direction):
            guard direction == .toRussian ? (toRussian && english) : (toEnglish && russian) else { return .unavailable }
            if listening && direction.source != language { return notes ? .notes : .switching }
        default: return .stale
        }
        return listening ? .apply : .consent
    }
}

// Never pass dictation through the command router. The only recognized
// control is an explicit, standalone request to move the text overlay.
struct DictationTranscript {
    private(set) var text: PlaybackTranscript

    init(language: String) { text = PlaybackTranscript(language: language) }

    mutating func receive(_ words: String, complete: Bool, now: TimeInterval) -> CaptionPosition? {
        if let command = CaptionRequest.parse(words, listening: false), command.action == .move {
            if complete {
                text.append("", complete: true, now: now)
                return command.position
            }
        } else {
            text.append(words, complete: complete, now: now)
        }
        return nil
    }

    mutating func expire(now: TimeInterval) { text.expire(now: now) }
}

// Only these bounded, local captions cross the panel's private pipe. A draft
// keeps its ID until the recognizer finishes that phrase or withdraws it.
struct PlaybackTranscript {
    struct Line {
        let id: Int
        let text: String
        let draft: Bool
        let heardAt: TimeInterval
    }

    private(set) var lines = [Line]()
    private var next = 1
    let language: String

    init(language: String) { self.language = language }

    func excerpt(_ selection: [Line]) -> Self {
        var result = Self(language: language)
        result.lines = selection
        result.next = (selection.last?.id ?? 0) + 1
        return result
    }

    mutating func expire(now: TimeInterval) {
        lines.removeAll { now - $0.heardAt >= 60 }
    }

    mutating func append(_ text: String, complete: Bool, now: TimeInterval) {
        expire(now: now)
        if lines.last?.draft == true { lines.removeLast() }
        let clean = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if !clean.isEmpty {
            lines.append(Line(id: next, text: String(clean.prefix(512)), draft: !complete, heardAt: now))
        }
        if complete { next += 1 }
        while lines.count > 40 || lines.reduce(0, { $0 + $1.text.utf8.count }) > 6400 {
            lines.removeFirst()
        }
    }

    var readable: String {
        lines.map { $0.text + ($0.draft ? "…" : "") }.joined(separator: "\n")
    }

    // Display-only projection. Keep the original language and text in the
    // computer audio source so that a model question quotes the actual media.
    func translated(to language: String, using lookup: (Line) -> (String, Bool)?) -> Self {
        var result = Self(language: language)
        result.lines = lines.compactMap { line in
            guard let (text, pending) = lookup(line) else { return nil }
            return Line(id: line.id, text: text, draft: line.draft || pending, heardAt: line.heardAt)
        }
        return result
    }

    var payload: [String: Any] {
        let items: [[String: Any]] = lines.map { ["id": $0.id, "text": $0.text, "draft": $0.draft] }
        return ["language": language, "lines": items]
    }
}
