import Foundation

// Incoming drafts replace each other. A command to start taking notes
// excludes any sentence already in progress, including its later revisions.
struct NoteBuffer {
    private var cursor: Int
    private var pending = [PlaybackTranscript.Line]()
    private var draft: PlaybackTranscript.Line?
    private let source: PlaybackTranscript

    init(after current: PlaybackTranscript) {
        source = PlaybackTranscript(language: current.language)
        cursor = current.lines.last?.id ?? 0
    }

    mutating func receive(_ transcript: PlaybackTranscript) {
        guard transcript.language == source.language else { return }
        draft = nil
        for line in transcript.lines where line.id > cursor {
            if line.draft { draft = line }
            else { pending.append(line); cursor = line.id }
        }
    }

    var full: Bool {
        pending.count >= 16 || pending.reduce(0, { $0 + $1.text.utf8.count }) >= 3000
    }

    mutating func take(final: Bool) -> PlaybackTranscript? {
        if final, let draft = draft {
            pending.append(draft)
            cursor = draft.id
            self.draft = nil
        }
        guard !pending.isEmpty else { return nil }
        var size = 0, count = 0
        for line in pending.prefix(40) {
            size += line.text.utf8.count
            if size > 6400 { break }
            count += 1
        }
        guard count > 0 else { return nil }
        defer { pending.removeFirst(count) }
        return source.excerpt(Array(pending.prefix(count)))
    }
}

// One file per explicit command. Neither the model nor media can select
// a path. Exclusive creation and a retained descriptor prevent overwrites.
final class MediaNotes {
    typealias Summarize = (PlaybackTranscript, @escaping (String?) -> Void) -> Void
    private let task = MediaTask()
    private let directory: URL
    private let summarize: Summarize?
    private var file: FileHandle?
    private var timer: Timer?
    private var buffer: NoteBuffer?
    private var queue = [PlaybackTranscript]()
    private var working = false
    private var generation = 0
    private var degraded = false
    private(set) var location: URL?
    private(set) var preview = ""
    var onNotice: (String, Bool) -> Void = { _, _ in }
    var recording: Bool { buffer != nil }
    var saving: Bool { file != nil && !recording }

    init(directory: URL? = nil, summarize: Summarize? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Codex Vision", isDirectory: true)
        self.summarize = summarize
    }

    func begin(_ current: PlaybackTranscript, once: Bool = false) {
        guard file == nil else {
            onNotice(recording ? "Уже веду заметки." : "Ещё сохраняю предыдущие заметки.", false)
            return
        }
        if once && current.lines.isEmpty { onNotice("За последнюю минуту речи не было.", false); return }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stamp = format.string(from: Date())
        let url = directory.appendingPathComponent("Заметки \(stamp) \(UUID().uuidString.prefix(6)).md")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: Data("# Заметки по аудио · \(stamp)\n\n".utf8))
            file = handle
        } catch {
            onNotice("Не удалось создать файл в «Документы/Codex Vision». Проверьте доступ к папке.", true)
            return
        }
        location = url
        preview = ""
        degraded = false
        generation &+= 1
        if once {
            queue.append(current)
            onNotice("Делаю конспект за последнюю минуту…", false)
            pump()
        } else {
            buffer = NoteBuffer(after: current)
            timer = Timer.scheduledTimer(withTimeInterval: 35, repeats: true) { [weak self] _ in self?.flush() }
            onNotice("Веду заметки в «Документы/Codex Vision». Чтобы закончить, скажите «Сохрани заметки».", false)
        }
    }

    func receive(_ current: PlaybackTranscript) {
        guard recording else { return }
        buffer?.receive(current)
        if buffer?.full == true { flush() }
    }

    func flush() {
        if let part = buffer?.take(final: false) { queue.append(part) }
        pump()
    }

    func finish() {
        guard recording else { return }
        retireBuffer()
        if working || !queue.isEmpty { onNotice("Сохраняю заметки…", false) }
        pump()
    }

    private func retireBuffer() {
        timer?.invalidate()
        timer = nil
        while let part = buffer?.take(final: true) { queue.append(part) }
        buffer = nil
    }

    private func pump() {
        guard file != nil else { return }
        // Keep a bounded backlog even on a very slow or disconnected link.
        if queue.count > 4 { closeLocally(); return }
        guard !working else { return }
        guard let part = queue.first else {
            if !recording { close(notify: true) }
            return
        }
        working = true
        let token = generation
        let complete: (String?) -> Void = { [weak self] result in
            guard let self = self, self.generation == token, self.working else { return }
            self.working = false
            self.queue.removeFirst()
            if self.save(result, for: part) { self.pump() }
        }
        if let summarize = summarize { summarize(part, complete) }
        else { task.run(.notes, transcript: part, completion: complete) }
    }

    // Stopping sharing must not issue another model request. Preserve a
    // short, labelled local excerpt from the explicitly requested notes.
    func closeLocally() {
        guard file != nil else { return }
        retireBuffer()
        generation &+= 1
        task.cancel()
        working = false
        for part in queue {
            if !save(nil, for: part) { return }
        }
        close(notify: false)
    }

    @discardableResult
    private func save(_ result: String?, for part: PlaybackTranscript) -> Bool {
        guard let file = file else { return false }
        let text: String
        if let result = result, !result.isEmpty {
            if result == "—" { return true }
            text = result
        } else {
            degraded = true
            let excerpts = part.lines.sorted { $0.text.count > $1.text.count }.prefix(2).sorted { $0.id < $1.id }
            text = "Фрагменты без обработки Codex\n" + excerpts.map {
                "- " + $0.text.prefix(220) + ($0.draft || $0.text.count > 220 ? "…" : "")
            }.joined(separator: "\n")
        }
        // Plain bullets only. Don't embed remote images or HTML from speech.
        let safe = text.replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: "[", with: "&#91;")
        do {
            try file.write(contentsOf: Data((safe + "\n\n").utf8))
            preview = String((preview + text + "\n\n").suffix(6000))
            return true
        } catch {
            close(notify: false)
            onNotice("Не удалось дописать заметки. Запись остановлена.", true)
            return false
        }
    }

    private func close(notify: Bool) {
        generation &+= 1
        timer?.invalidate()
        timer = nil
        buffer = nil
        working = false
        queue.removeAll()
        task.cancel()
        let handle = file
        file = nil
        do { try handle?.close() }
        catch { onNotice("Не удалось завершить запись файла заметок.", true); return }
        if notify, let url = location {
            let status = preview.isEmpty ? "Не нашёл содержательной речи." :
                (degraded ? "Часть заметок сохранена как фрагменты без обработки Codex." : "Заметки сохранены.")
            onNotice(status + "\nДокументы/Codex Vision/" + url.lastPathComponent, degraded)
        }
    }
}
