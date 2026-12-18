import AppKit

struct Hint: Decodable {
    let kind: String
    let x, y: CGFloat
    var width, height: CGFloat?
    var label, color: String?
    var points: [[CGFloat]]?
    var detail, size, side: String?
    // Only the person at the panel may pin a hint across requests.
    var pinned = false

    private enum CodingKeys: String, CodingKey {
        case kind, x, y, width, height, label, color, points, detail, size, side
    }

    var vertices: [NSPoint] {
        [NSPoint(x: x, y: y)] + (points ?? []).compactMap {
            $0.count == 2 ? NSPoint(x: $0[0], y: $0[1]) : nil
        }
    }

    var extent: NSRect {
        vertices.reduce(NSRect(x: x, y: y, width: width ?? 1, height: height ?? 1)) {
            $0.union(NSRect(origin: $1, size: NSSize(width: 1, height: 1)))
        }
    }
}

struct PanelWindow: Decodable {
    let id, app: String
    let title: String?
    let on_screen: Bool?
    var isEditor: Bool {
        let name = app.lowercased()
        return name.contains("visual studio code") || name == "code" || name == "vscode"
    }

    var name: String {
        let suffix = on_screen == false ? " · вне экрана" : ""
        if let title = title, !title.isEmpty, title != app {
            return "\(app) — \(title.prefix(54))\(title.count > 54 ? "…" : "")\(suffix)"
        }
        return app + suffix
    }
}

enum ScreenRequest {
    case inventory, editorStatus, editorView, desktop, none

    static func parse(_ raw: String) -> ScreenRequest {
        let text = raw.lowercased().replacingOccurrences(of: "ё", with: "е")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if ["какие окна открыты", "какие у меня открыты окна", "какие окна ты видишь", "что у меня открыто",
            "список окон", "покажи список окон", "какие приложения открыты", "list windows", "what windows are open"].contains(text) {
            return .inventory
        }
        if ["весь рабочий стол", "всем рабочем столе", "всех мониторах", "все экраны",
            "whole desktop", "entire desktop", "all displays"].contains(where: text.contains) { return .desktop }
        if ["vs code", "visual studio code", "vscode", "ви эс код", "вс код", "в с код"].contains(where: text.contains) {
            if ["запущен", "открыт ли", "видишь ли", "ты видишь", "видишь vs", "is vs code open"].contains(where: text.hasPrefix) {
                return .editorStatus
            }
            if ["покажи", "проверь", "что ", "что в", "посмотри", "прочитай", "смотри", "look at", "what"].contains(where: text.hasPrefix) {
                return .editorView
            }
        }
        return .none
    }
}

// A draft is pure local parsing. Only a final command may use it, and only
// while both the words and the playback context still match.
struct CommandIntent {
    private let words: String
    private let listening: Bool
    private let spoken: Bool
    let media: MediaRequest?
    let captions: CaptionRequest?
    let screen: ScreenRequest

    init(_ text: String, listening: Bool, spoken: Bool = false) {
        words = text
        self.listening = listening
        self.spoken = spoken
        media = MediaRequest.parse(text, listening: listening)
        captions = CaptionRequest.parse(text, listening: listening, spoken: spoken)
        screen = ScreenRequest.parse(text)
    }

    func finalized(_ text: String, listening: Bool) -> CommandIntent {
        if matches(text, listening: listening) { return self }
        return CommandIntent(text, listening: listening, spoken: spoken)
    }

    func matches(_ text: String, listening: Bool) -> Bool {
        words == text && self.listening == listening
    }

    var preparesWindowList: Bool {
        media == nil && captions == nil && (screen == .inventory || screen == .editorStatus || screen == .editorView)
    }
}

// A partial reply is presentation only. Only a completed item can survive
// the end of a turn, and its text replaces (never appends to) the preview.
struct ReplyStream {
    private(set) var id = ""
    private(set) var text = ""
    private(set) var complete = false

    var visible: String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return body == "✓" ? "" : body
    }

    mutating func receive(_ event: Event) -> Bool {
        let item = event.id ?? ""
        switch event.type {
        case "answer_delta":
            guard !item.isEmpty, let part = event.text, !part.isEmpty else { return false }
            if item != id { self = ReplyStream() }
            guard !complete, text.utf8.count + part.utf8.count <= 64 * 1024 else { return false }
            id = item
            text += part
        case "answer":
            id = item
            text = (event.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            complete = true
        case "answer_clear":
            guard !complete, id == item else { return false }
            self = ReplyStream()
        default: return false
        }
        return true
    }
}

struct Event: Decodable {
    let type: String
    var id, name, text, mode: String?
    var position: String?
    var x, y: Int?
    var scan_id: UInt64?
    var labels: [VideoLine]?
    var revision: UInt64?
    var marks: [Hint]?
    var count, total: Int?
    var local_ms: Int?
    var preview_id: UInt64?
    var confirm, can_resume, retrying, forbidden: Bool?
    var model: String?
    var models: [String: Bool]?
    var windows: [PanelWindow]?
    var windows_usage: [UsageWindow]?

    var waitStatus: String? {
        guard type == "waiting", let seconds = count, seconds >= 0 else { return nil }
        if forbidden == true { return "Нет доступа · 403" }
        let retry = retrying == true
        if seconds == 0 { return retry ? "Codex пробует снова…" : "" }
        let elapsed = String(format: "%d:%02d", seconds / 60, seconds % 60)
        return (retry ? "Codex · повтор " : "Жду Codex · ") + elapsed
    }
}

// One helper for one interaction history. Frames go directly from Go to
// Codex, never through an on-disk file or the panel's text renderer.
final class Session {
    private let appURL: URL
    private let executable: String?
    var receive: (Event) -> Void = { _ in }
    private var running: Process?
    private var writer: FileHandle?
    private var ready = false
    private var pending = [Data]()
    private let sendQueue = DispatchQueue(label: "vision.input")
    private(set) var guide = true

    var pid: pid_t? { running?.processIdentifier }
    var connected: Bool { running != nil }

    init(appURL: URL = Bundle.main.bundleURL, executable: String? = nil) {
        self.appURL = appURL
        self.executable = executable
    }

    // Both bin/App.app and bin/live-build/App.app belong to the same
    // project. A staged build must use the same local read limits.
    static func projectFolder(for app: URL) -> URL {
        let folder = app.deletingLastPathComponent()
        let parent = folder.deletingLastPathComponent()
        if folder.lastPathComponent == "live-build", parent.lastPathComponent == "bin" {
            return parent.deletingLastPathComponent()
        }
        return parent
    }
    static let project = projectFolder(for: Bundle.main.bundleURL)
    static var config: String? {
        if let configured = ProcessInfo.processInfo.environment["CODEX_VISION_CONFIG"], !configured.isEmpty {
            return configured
        }
        for file in ["config.json", "configs/config.macos.local.json"] {
            let path = project.appendingPathComponent(file).path
            if FileManager.default.isReadableFile(atPath: path) { return path }
        }
        return nil
    }

    static var cli: String? {
        let env = ProcessInfo.processInfo.environment
        let paths = [env["CODEX_VISION_CLI"], Bundle.main.object(forInfoDictionaryKey: "VisionCLI") as? String,
                     "/opt/homebrew/bin/codex", "/usr/local/bin/codex", "/Applications/Codex.app/Contents/Resources/codex"]
        return paths.compactMap { $0 }.first { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }
    }

    @discardableResult
    func start(guide: Bool, mock: Bool = false) -> Bool {
        guard running == nil else { return true }
        self.guide = guide
        let task = Process(), input = Pipe(), output = Pipe()
        task.executableURL = appURL.appendingPathComponent("Contents/Helpers/vision-session")
        task.currentDirectoryURL = Self.projectFolder(for: appURL)
        var args = ["--codex", executable ?? Session.cli ?? ""]
        if mock { args.append("--mock") }
        if !guide { args.append("--assist") }
        if !mock, let config = Session.config { args += ["--config", config] }
        task.arguments = args
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            receive(Event(type: "fatal", text: "Помощник не запустился. Пересоберите Codex Vision.app."))
            return false
        }
        running = task
        writer = input.fileHandleForWriting
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reader = output.fileHandleForReading
            var buffer = Data()
            let decoder = JSONDecoder()
            while true {
                let part = reader.availableData
                if part.isEmpty { break }
                buffer.append(part)
                if buffer.count > 2_097_152 { break }
                while let newline = buffer.firstIndex(of: 10) {
                    let line = buffer.prefix(upTo: newline)
                    if let event = try? decoder.decode(Event.self, from: line) {
                        DispatchQueue.main.async { self?.accept(event, from: task) }
                    }
                    buffer.removeSubrange(...newline)
                }
            }
            DispatchQueue.main.async {
                guard let self = self, self.running === task else { return }
                self.close()
                self.receive(Event(type: "fatal", text: "Соединение с Codex закрыто. Отправьте новую команду для подключения."))
            }
        }
        return true
    }

    private func accept(_ event: Event, from task: Process) {
        guard running === task else { return }
        if event.type == "local_ready" || event.type == "ready" {
            ready = true
            for data in pending { send(data) }
            pending.removeAll()
        } else if event.type == "fatal" {
            close()
        }
        receive(event)
    }

    private func send(_ line: Data) {
        guard let sink = writer else { return }
        sendQueue.async { try? sink.write(contentsOf: line) }
    }

    func readUsage() {
        if ready { send(Data("{\"type\":\"usage\"}\n".utf8)) }
    }

    func listWindows(preview: UInt64 = 0, phrase: String = "", scope: String = "") {
        var fields: [String: Any] = ["type": "windows"]
        if preview != 0 {
            fields["quick"] = true
            fields["preview_id"] = preview
            fields["text"] = phrase
            fields["scope"] = scope
        }
        guard var line = try? JSONSerialization.data(withJSONObject: fields) else { return }
        line.append(10)
        if ready { send(line) } else { pending.append(line) }
    }

    func startLive() {
        let line = Data("{\"type\":\"live_start\",\"scope\":\"desktop\"}\n".utf8)
        if ready { send(line) } else { pending.append(line) }
    }

    // Both initial requests and corrections cross this boundary. Only a
    // read-only LIVE session may receive words from another application.
    static func playbackFields(guide: Bool, live: Bool, audio: PlaybackTranscript?, panel: CaptionState?) -> [String: Any] {
        var fields = [String: Any]()
        if guide, live, let audio { fields["audio"] = audio.payload }
        if let panel {
            var state = panel.payload
            if !guide, live, panel.listening { state["local_playback"] = true }
            fields["panel"] = state
        }
        return fields
    }

    func submit(_ text: String, speed: String, feed: Bool, quick: Bool, model: String, priority: Bool,
                scope: String = "", live: Bool = false, audio: PlaybackTranscript? = nil,
                panel: CaptionState? = nil, preferences: String = "", resume: Bool = false, preview: UInt64 = 0) {
        var command: [String: Any] = ["type": "submit", "text": text, "speed": speed, "feed": feed, "quick": quick,
                                     "model": model, "priority": priority, "scope": scope, "live": live]
        if resume { command["resume"] = true }
        if preview != 0 { command["preview_id"] = preview }
        if !preferences.isEmpty { command["preferences"] = preferences }
        for (key, value) in Self.playbackFields(guide: guide, live: live, audio: audio, panel: panel) {
            command[key] = value
        }
        guard var data = try? JSONSerialization.data(withJSONObject: command), data.count < 65534 else {
            receive(Event(type: "error", text: "Слишком длинная команда. Сократите текст."))
            return
        }
        data.append(10)
        if ready { send(data) }
        else { pending.append(data) }
    }

    func updateAudio(_ audio: PlaybackTranscript) {
        guard ready, guide else { return }
        let event: [String: Any] = ["type": "audio_update", "audio": audio.payload]
        guard var data = try? JSONSerialization.data(withJSONObject: event), data.count < 65534 else { return }
        data.append(10)
        send(data)
    }

    func stopAudio() {
        if ready { send(Data("{\"type\":\"audio_off\"}\n".utf8)) }
    }

    func scanVideo(_ region: NSRect, id: UInt64, after: UInt64) -> Bool {
        guard ready, let top = NSScreen.screens.first?.frame.maxY else { return false }
        let crop = ["x": Int(region.minX), "y": Int(top - region.maxY),
                    "width": Int(region.width), "height": Int(region.height)]
        let command: [String: Any] = ["type": "video_text", "scope": "desktop", "live": true,
                                      "scan_id": id, "after": after, "region": crop]
        guard var line = try? JSONSerialization.data(withJSONObject: command) else { return false }
        line.append(10)
        send(line)
        return true
    }

    func stopVideoText() {
        if ready { send(Data("{\"type\":\"video_text_off\"}\n".utf8)) }
    }

    func captionResult(id: String, result: String) {
        let reply = ["type": "caption_result", "caption_id": id, "caption_result": result]
        guard ready, var line = try? JSONSerialization.data(withJSONObject: reply) else { return }
        line.append(10)
        send(line)
    }

    func preview(_ phrase: String, id: UInt64, scope: String = "", windows: Bool = false) {
        guard ready, phrase.utf8.count <= 400 else { return }
        let command: [String: Any] = ["type": "preview", "text": phrase, "preview_id": id,
                                      "quick": true, "scope": scope, "prepare_windows": windows]
        guard var data = try? JSONSerialization.data(withJSONObject: command) else { return }
        data.append(10)
        send(data)
    }

    func stop(keepLive: Bool = false, takeover: Bool = false) {
        pending.removeAll()
        if ready && takeover { send(Data("{\"type\":\"takeover\"}\n".utf8)) }
        else if ready { send(Data((keepLive ? "{\"type\":\"cancel_task\"}\n" : "{\"type\":\"stop\"}\n").utf8)) }
        else { close(); receive(Event(type: "stopped")) }
    }

    func hold() {
        let line = Data("{\"type\":\"hold\"}\n".utf8)
        if ready { send(line) } else if !pending.isEmpty { pending.append(line) }
    }

    func close() {
        let old = running
        running = nil
        ready = false
        pending.removeAll()
        if let sink = writer { sendQueue.async { try? sink.close() } }
        writer = nil
        // EOF cancels Go contexts before the helper releases any held input.
        if let old = old, old.isRunning { old.terminate() }
    }
}
