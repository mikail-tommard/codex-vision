import Foundation

// Local agreement over successive translations. A previous guess is *not*
// visible. Only a group of confirmed words or the final sentence is shown.
// The native decoder is then constrained by that prefix on future revisions.
struct TranslatedPhrase {
    private(set) var visible = ""
    private(set) var finished = false
    private var hypothesis = [String]()
    private var previousSource = ""
    private var previousWords = 0
    private var previousTime = 0.0
    private var committedAt = 0

    func needs(_ line: PlaybackTranscript.Line) -> Bool {
        guard !finished else { return false }
        if !line.draft { return true }
        guard previousSource != line.text else { return false }
        let count = line.text.split(separator: " ").count
        // Never translate each token separately. Wait for actual context
        // and for enough new words to reconsider the uncommitted tail.
        return count >= 3 && (count >= previousWords + 2 || line.heardAt - previousTime >= 1)
    }

    mutating func receive(_ text: String, for line: PlaybackTranscript.Line) {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let source = line.text.split(separator: " ")
        let count = source.count
        let stableOpening = previousWords >= 3 && source.prefix(3).elementsEqual(previousSource.split(separator: " ").prefix(3))
        previousSource = line.text
        previousTime = line.heardAt
        previousWords = count
        let normalized = words.joined(separator: " ")
        if !line.draft {
            // The decoder keeps the confirmed prefix. Don't lose source
            // words even if a model returns an empty result.
            visible = normalized.isEmpty ? line.text : normalized
            finished = true
            return
        }
        let displayed = visible.split(separator: " ").count
        var common = 0
        for (old, new) in zip(hypothesis, words) {
            if old != new { break }
            common += 1
        }
        let hadContext = !hypothesis.isEmpty
        hypothesis = words
        guard hadContext, normalized.hasPrefix(visible), words.count >= displayed + 4 else { return }
        // Keep a lookahead word in each language. Stop before terminal
        // punctuation which often changes as the speaker continues.
        var limit = min(common, words.count - 2)
        // A very short first chunk often lacks the verb or time qualifier.
        // If recognition confirms the opening and several more words are
        // available, show a short clause with at least three words in reserve.
        if displayed == 0 && stableOpening && count >= 8 && words.count >= 6 {
            limit = max(limit, 3)
        }
        // A long sentence can have no stable literal prefix because the
        // translator keeps reordering it. Commit a short clause with a
        // larger lookahead to keep live captions moving during monologues.
        if limit - displayed < 3 && count - committedAt >= 10 {
            limit = max(limit, words.count - 4)
        }
        while limit > displayed, let end = words[limit - 1].last, ".!?".contains(end) { limit -= 1 }
        guard limit >= displayed + 3 else { return }
        visible = words.prefix(limit).joined(separator: " ")
        committedAt = count
    }
}

// Main-thread state. Only the newest version of each unfinished phrase
// matters. A slow translator must not create a growing queue of stale words.
final class LiveTranslation {
    private let contents: URL
    private var running: Process?
    private var writer: FileHandle?
    private var timer: Timer?
    private var ready = false
    private var active: PlaybackTranscript.Line?
    private var translated = [Int: TranslatedPhrase]()
    private var firstID: Int?
    private(set) var pair: VideoTranslation?
    var onChange: () -> Void = {}
    var onFailure: () -> Void = {}

    init(contents: URL = OfflineSpeech.contents) { self.contents = contents }

    private var helper: URL { contents.appendingPathComponent("Helpers/vision-translate") }
    private func folder(_ pair: VideoTranslation) -> URL {
        contents.appendingPathComponent("Resources/Translation/" + pair.rawValue)
    }

    func available(_ pair: VideoTranslation) -> Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: helper.path) &&
            ["model/model.bin", "model/config.json", "model/shared_vocabulary.json", "sentencepiece.model"]
            .allSatisfy { fm.isReadableFile(atPath: folder(pair).appendingPathComponent($0).path) }
    }

    func start(_ selection: VideoTranslation) {
        if selection == pair, running != nil { return }
        stop()
        guard available(selection) else { onFailure(); return }
        let task = Process(), input = Pipe(), output = Pipe()
        task.executableURL = helper
        task.arguments = [folder(selection).path]
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        // Do not pass CLI credentials or other application settings to the decoder.
        task.environment = ["OMP_WAIT_POLICY": "PASSIVE", "KMP_BLOCKTIME": "0"]
        do { try task.run() } catch { onFailure(); return }
        pair = selection
        running = task
        writer = input.fileHandleForWriting
        armTimeout()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            let reader = output.fileHandleForReading
            while true {
                let part = reader.availableData
                if part.isEmpty { break }
                buffer.append(part)
                if buffer.count > 16384 { break }
                while let newline = buffer.firstIndex(of: 10) {
                    let output = String(decoding: buffer.prefix(upTo: newline), as: UTF8.self)
                    buffer.removeSubrange(...newline)
                    DispatchQueue.main.async { self?.accept(output, from: task) }
                }
            }
            DispatchQueue.main.async {
                if self?.running === task { self?.fail() }
            }
        }
    }

    private func armTimeout() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in self?.fail() }
    }

    private func accept(_ line: String, from task: Process) {
        guard task === running else { return }
        timer?.invalidate()
        if !ready {
            guard line == "ready" else { fail(); return }
            ready = true
        } else {
            guard let request = active else { fail(); return }
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            translated[request.id, default: TranslatedPhrase()].receive(text, for: request)
            active = nil
        }
        onChange()
    }

    func render(_ input: PlaybackTranscript) -> PlaybackTranscript {
        guard let pair = pair, pair.source == input.language else { return input }
        let live = Set(input.lines.map(\.id))
        translated = translated.filter { live.contains($0.key) }
        // Start at the current phrase. Keep every subsequent final sentence
        // queued in order, even if a slow decoder falls behind by >3 lines.
        if firstID == nil { firstID = input.lines.last?.id }
        if ready, active == nil, let writer = writer,
           let request = input.lines.first(where: { line in
               line.id >= (firstID ?? 0) && (translated[line.id] ?? TranslatedPhrase()).needs(line)
           }) {
            active = request
            armTimeout()
            let prefix = translated[request.id]?.visible ?? ""
            let type = request.draft ? "D" : "F"
            let line = type + "\t" + prefix + "\t" + request.text + "\n"
            do { try writer.write(contentsOf: Data(line.utf8)) }
            catch { fail(); return input }
        }
        return input.translated(to: pair.target) { line in
            guard let value = translated[line.id], !value.visible.isEmpty else { return nil }
            return (value.visible, !value.finished)
        }
    }

    private func fail() {
        stop()
        onFailure()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        let task = running
        running = nil
        ready = false
        active = nil
        translated.removeAll()
        firstID = nil
        pair = nil
        try? writer?.close()
        writer = nil
        if let task = task, task.isRunning { task.terminate() }
    }

    deinit { stop() }
}
