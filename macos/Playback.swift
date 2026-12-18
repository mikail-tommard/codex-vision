import Foundation

enum CaptionPosition: String, CaseIterable {
    case panel = "Под панелью", video = "Под видео", overVideo = "Поверх видео", cursor = "У курсора"
    case nearVideo = "Рядом с видео", leftVideo = "Слева от видео", rightVideo = "Справа от видео", aboveVideo = "Над видео"
    case topLeft = "Слева сверху", top = "Сверху", topRight = "Справа сверху"
    case left = "Слева", center = "По центру", right = "Справа"
    case bottomLeft = "Слева снизу", bottom = "Снизу", bottomRight = "Справа снизу"

    var followsPlayer: Bool { [.video, .overVideo, .nearVideo, .leftVideo, .rightVideo, .aboveVideo].contains(self) }
    var toolName: String {
        switch self {
        case .panel: return "panel"
        case .video: return "below_video"
        case .overVideo: return "over_video"
        case .nearVideo: return "beside_video"
        case .leftVideo: return "left_of_video"
        case .rightVideo: return "right_of_video"
        case .aboveVideo: return "above_video"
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
            (.nearVideo, ["рядом с плеером", "рядом с роликом", "возле видео", "около видео", "next to the video"]),
            (.rightVideo, ["справа от плеера", "справа от ролика", "справа от окна видео", "right of the video"]),
            (.leftVideo, ["слева от плеера", "слева от ролика", "слева от окна видео", "left of the video"]),
            (.aboveVideo, ["над роликом", "над плеером", "above the video"]),
            (.video, ["под видео", "под этим видео", "под роликом", "под плеером", "below the video", "under the video"]),
            (.overVideo, ["внизу видео", "на видео", "поверх видео", "поверх ролика", "на самом видео",
                          "поверх плеера", "поверх этого видео", "over the video", "on the video"]),
            (.cursor, ["у курсора", "под курсором", "возле курсора", "рядом с курсором",
                       "там где курсор", "там где мышка", "где курсор", "где сейчас курсор", "где мышка",
                       "вот здесь", "вот тут", "вот сюда", "сюда", "здесь", "тут", "at the cursor", "here"]),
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

// Physical offsets are in Mac points. Screen coordinates use a top-left
// origin on the pointer's display. Only a verified panel image can supply
// absolute desktop coordinates spanning several monitors.
enum CaptionTarget: Equatable {
    case percent(Int, Int), screen(Int, Int), offset(Int, Int), desktop(Int, Int)

    private static let spoken: [String: Int] = [
        "ноль": 0, "один": 1, "два": 2, "три": 3, "четыре": 4, "пять": 5, "шесть": 6,
        "семь": 7, "восемь": 8, "девять": 9, "десять": 10, "одиннадцать": 11, "двенадцать": 12,
        "тринадцать": 13, "четырнадцать": 14, "пятнадцать": 15, "шестнадцать": 16,
        "семнадцать": 17, "восемнадцать": 18, "девятнадцать": 19, "двадцать": 20,
        "тридцать": 30, "сорок": 40, "пятьдесят": 50, "шестьдесят": 60, "семьдесят": 70,
        "восемьдесят": 80, "девяносто": 90, "сто": 100, "двести": 200, "триста": 300,
        "четыреста": 400, "пятьсот": 500, "шестьсот": 600, "семьсот": 700, "восемьсот": 800,
        "девятьсот": 900, "тысяча": 1000, "тысячу": 1000
    ]

    private static func number(_ words: inout ArraySlice<String>) -> Int? {
        guard let first = words.first else { return nil }
        if let n = Int(first), (0...32768).contains(n) { words.removeFirst(); return n }
        guard var value = spoken[first] else { return nil }
        words.removeFirst()
        for unit in [1000, 100, 10] {
            guard value >= unit, value % unit == 0, let next = words.first,
                  let n = spoken[next], n > 0, n < unit else { continue }
            value += n
            words.removeFirst()
        }
        return value
    }

    static func parse(_ text: String) -> Self? {
        var words = text.split(separator: " ").map(String.init)[...]
        func eat(_ options: String...) -> Bool {
            guard let next = words.first, options.contains(next) else { return false }
            words.removeFirst()
            return true
        }
        let short = eat("чуть", "немного")
        _ = eat("на", "в")
        _ = eat("точку", "координаты", "позицию")
        let directions = ["выше": (0,-1), "вверх": (0,-1), "ниже": (0,1), "вниз": (0,1),
                          "правее": (1,0), "вправо": (1,0), "левее": (-1,0), "влево": (-1,0)]
        if let first = words.first, let d = directions[first] {
            words.removeFirst()
            _ = eat("на")
            let amount = number(&words) ?? (short ? 24 : 56)
            _ = eat("пикселей", "пикселя", "пиксель", "точек")
            guard words.isEmpty, (1...8192).contains(amount) else { return nil }
            return .offset(d.0 * amount, d.1 * amount)
        }
        guard let a = number(&words) else { return nil }
        _ = eat("пикселей", "пикселя", "пиксель", "точек")
        if words.count == 1, let d = directions[words.first!], (1...8192).contains(a) {
            return .offset(d.0 * a, d.1 * a)
        }
        let percent = eat("процентов", "процента", "процент")
        _ = eat("слева")
        _ = eat("и", "на")
        _ = eat("на")
        guard let b = number(&words) else { return nil }
        let percentY = eat("процентов", "процента", "процент")
        _ = eat("сверху")
        guard words.isEmpty else { return nil }
        if percent || percentY { return a <= 100 && b <= 100 ? .percent(a, b) : nil }
        return .screen(a, b)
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
        case hideLabels, selectVideo
    }
    let action: Action
    let position: CaptionPosition?
    let target: CaptionTarget?
    let videoText: Bool
    init(_ action: Action, _ position: CaptionPosition? = nil, target: CaptionTarget? = nil, videoText: Bool = false) {
        self.action = action
        self.position = target == nil ? position : .cursor
        self.target = target
        self.videoText = videoText
    }
    static let show = Self(.show)
    static let hide = Self(.hide)
    static let history = Self(.history)

    // The model can only select a native display action and placement.
    // It cannot supply any subtitle text, turn on a mic or choose a file.
    static func fromPanelTool(mode: String, placement: String, x: Int? = nil, y: Int? = nil) -> Self? {
        let place = CaptionPosition.allCases.first { $0.toolName == placement }
        var target: CaptionTarget?
        if let x, let y {
            switch placement {
            case "desktop_point" where (-65536...98304).contains(x) && (-65536...98304).contains(y):
                target = .desktop(x, y)
            case "percent" where (0...100).contains(x) && (0...100).contains(y):
                target = .percent(x, y)
            case "offset" where (-8192...8192).contains(x) && (-8192...8192).contains(y) && (x != 0 || y != 0):
                target = .offset(x, y)
            default: return nil
            }
        } else if x != nil || y != nil || (place == nil && placement != "keep") { return nil }
        switch mode {
        case "original": return Self(.show, place, target: target)
        case "translate_ru": return Self(.translate(.toRussian), place, target: target)
        case "translate_all_ru": return Self(.translate(.toRussian), place, target: target, videoText: true)
        case "translate_en": return Self(.translate(.toEnglish), place, target: target)
        case "move" where place != nil || target != nil: return Self(.move, place, target: target)
        case "hide" where placement == "keep": return .hide
        case "hide_labels" where placement == "keep": return Self(.hideLabels)
        default: return nil
        }
    }

    private static func specificLocation(_ text: String) -> Self? {
        let moves = ["поставь перевод", "поставь субтитры", "перенеси перевод", "перенеси субтитры",
                     "перемести перевод", "перемести субтитры", "сдвинь перевод", "сдвинь субтитры",
                     "подвинь перевод", "подвинь субтитры", "передвинь перевод", "передвинь субтитры",
                     "сдвинь плашку", "поставь плашку", "перевод", "субтитры"]
        for prefix in moves + ["показывай перевод", "выводи перевод", "переводи видео"] where text.hasPrefix(prefix + " ") {
            let tail = String(text.dropFirst(prefix.count + 1))
            if ["влево", "вправо", "вверх", "вниз"].contains(tail), !prefix.hasPrefix("сдвинь") { continue }
            if let point = CaptionTarget.parse(tail) {
                let action: Action = moves.contains(prefix) ? .move : .translate(.toRussian)
                return Self(action, target: point)
            }
        }
        return nil
    }

    static func parse(_ raw: String, listening: Bool, spoken: Bool = false) -> Self? {
        guard raw.utf8.count <= 400, !raw.contains("?"), !raw.contains("-"), !raw.contains("−") else { return nil }
        var text = raw.lowercased().replacingOccurrences(of: "ё", with: "е")
            .replacingOccurrences(of: "%", with: " процентов ")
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
        if spoken {
            // The small Russian recognizer often joins «речь и» and
            // confuses the imperative with the unstressed -е ending.
            text = text.replacingOccurrences(of: "переводе все", with: "переводи все")
                .replacingOccurrences(of: "переводе речи надписи", with: "переводи речь и надписи")
                .replacingOccurrences(of: "переводе речи надпись", with: "переводи речь и надписи")
            if text.hasPrefix("сдвинул перевод на ") {
                text = "сдвинь" + text.dropFirst("сдвинул".count)
            }
        }
        if ["выключи перевод надписей", "скрой перевод надписей", "скрой надписи", "оставь только перевод речи"].contains(text) {
            return Self(.hideLabels)
        }
        if ["выбери область видео", "выбрать область видео", "укажу область видео"].contains(text) { return Self(.selectVideo) }
        if let custom = specificLocation(text) { return custom }
        if listening, ["чуть выше", "чуть ниже", "чуть левее", "чуть правее",
                       "немного выше", "немного ниже", "немного левее", "немного правее"].contains(text),
           let shift = CaptionTarget.parse(text) { return Self(.move, target: shift) }
        var position = CaptionPosition.extract(&text)
        if position == nil && text.hasSuffix(" рядом") {
            text.removeLast(" рядом".count)
            position = .nearVideo
        }
        if position != nil && (text.contains("переводи") || text.contains("переводить")) {
            for suffix in [" и показывай перевод", " и выводи перевод", " и обозначай перевод", " и обозначать перевод",
                           " и показывать перевод", " и выводи", " и показывай"] {
                if text.hasSuffix(suffix) { text.removeLast(suffix.count); break }
            }
        }
        let starters = ["следи за видео и слушай и ", "следи за видео слушай и ", "следи за видео слушай ",
                        "следи и слушай видео и ", "следи и слушай видео ", "следить и слушать видео и ",
                        "следить и слушать видео ", "следи за видео и ", "слушай видео и ", "слушай видео ",
                        "смотри и слушай видео и ", "смотри и слушай видео ", "смотри видео и ", "следи за роликом и ", "слушай и "]
        var translation = text
        if let start = starters.first(where: { translation.hasPrefix($0) }) { translation.removeFirst(start.count) }
        if ["переводи видео и надписи", "переводи видео и текст", "переводи речь и надписи",
            "переводи речь и английские надписи", "переводи английские надписи", "переводи видео с надписями",
            "переводи речь и надписи на видео", "переводи голос и текст", "переводи речь и текст",
            "переводи надписи на видео", "переводи надписи", "переводи все", "переводить все", "переводи все на русский",
            "переводи все с английского на русский", "переводи все что слышишь и видишь",
            "переводи все включая надписи", "включи перевод надписей", "включи перевод речи и надписей"].contains(translation),
           listening || translation != text || text.contains("видео") || text.contains("надписи") ||
           text.contains("надписей") || text.contains("и текст") || text.contains("видишь") {
            return Self(.translate(.toRussian), position ?? .nearVideo, videoText: true)
        }
        if translation != text && ["переводи", "переводи на русский", "переводи речь", "показывай перевод",
                                    "выводи перевод", "переводи с английского на русский"].contains(translation) {
            return Self(.translate(.toRussian), position ?? .nearVideo)
        }
        if position != nil && text.hasSuffix(" и выводи") { text.removeLast(" и выводи".count) }
        if position != nil && text.hasSuffix(" субтитров") && !text.hasSuffix("перевод субтитров") {
            text = String(text.dropLast("субтитров".count)) + "субтитры"
        }
        if let position = position,
           listening && ["перевод", "плашку", "подвинь", "сдвинь", "сдвинь перевод"].contains(text) {
            return Self(.move, position)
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
            "перенеси текст", "перемести текст", "перенеси перевод", "перемести перевод", "поставь перевод",
            "передвинь перевод", "поставь плашку", "поставь текст", "подвинь перевод", "поставь", "передвинь",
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
    var videoText = false

    var mode: String {
        if !listening { return "audio_off" }
        if !visible { return "hidden" }
        guard let pair = pair else { return "original" }
        return pair == .toRussian ? "translate_ru" : "translate_en"
    }

    var payload: [String: Any] {
        ["revision": revision, "mode": mode, "video_language": language, "position": position.toolName, "video_text": videoText,
         "english_speech": english, "russian_speech": russian,
         "english_to_russian": toRussian, "russian_to_english": toEnglish]
    }

    enum Decision: String { case apply, consent, switching, notes, unavailable, stale }
    func decision(_ request: CaptionRequest, notes: Bool) -> Decision {
        switch request.action {
        case .hideLabels: return listening && videoText ? .apply : .stale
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
