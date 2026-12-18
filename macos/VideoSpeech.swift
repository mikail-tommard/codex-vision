import Foundation

// An audio capture owns one streaming decoder. No video text is routed into
// the microphone command parser, even when both streams are running.
protocol VideoDecoder: AnyObject {
    func acceptVideo(_ pcm: [Int16], level: CGFloat) throws -> SpeechStream.Update?
}

// Divide already recognized text, never raw samples, when several sentences
// arrive together. Keep the final words revisable until a phrase is complete.
struct VideoPhrases {
    private var consumed = 0
    private var anchor = [String]()
    private var last = ""

    mutating func receive(_ update: SpeechStream.Update) -> [SpeechStream.Update] {
        let words = update.text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var result = [SpeechStream.Update]()
        defer { if update.complete { self = VideoPhrases() } }
        if !anchor.isEmpty {
            // Re-align with a recent word boundary if an earlier partial
            // changed by a few words. Never replay a completed sentence.
            let lo = max(anchor.count, consumed - 4), hi = min(words.count, consumed + 4)
            if lo <= hi, let match = (lo...hi).filter({
                words[($0 - anchor.count)..<$0].elementsEqual(anchor)
            }).min(by: { abs($0 - consumed) < abs($1 - consumed) }) {
                consumed = match
            }
        }
        let joiners = ["and", "but", "because", "while", "so", "then", "when", "if", "и", "но", "когда", "если"]
        while consumed < words.count {
            let tail = words[consumed...]
            var boundary = tail.prefix(32).firstIndex { token in
                guard let end = token.last, ".!?".contains(end) else { return false }
                return token.count > 2 && !["Mr.", "Mrs.", "Dr.", "Ms.", "e.g.", "i.e."].contains(token)
            }.map { $0 + 1 }
            // Avoid retranslating an entire monologue every time ASR adds a
            // few words. Prefer a clause break with several words of lookahead.
            if boundary == nil && (tail.count >= 22 || tail.joined(separator: " ").count >= 320) {
                let limit = min(words.count - 1, consumed + 19)
                boundary = (min(consumed + 12, limit)...limit).last(where: {
                    $0 > consumed && (words[$0-1].hasSuffix(",") || joiners.contains(words[$0].lowercased()))
                }) ?? limit
            }
            guard let stop = boundary, stop > consumed else { break }
            let sentence = words[consumed..<stop].joined(separator: " ")
            result.append(.init(text: sentence, complete: true))
            last = ""
            consumed = stop
            anchor = Array(words[..<stop].suffix(3))
        }
        let rest = words.dropFirst(consumed).joined(separator: " ")
        if rest != last || (update.complete && !rest.isEmpty) {
            result.append(.init(text: rest, complete: update.complete))
            last = rest
        }
        return result
    }
}

extension SpeechStream: VideoDecoder {
    func acceptVideo(_ pcm: [Int16], level: CGFloat) throws -> SpeechStream.Update? {
        try process(pcm, level: level, segmentLimit: 12, waitForPause: true)
    }
}

final class EnglishVideoModel {
    private typealias Load = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?
    private typealias Open = @convention(c) (OpaquePointer) -> OpaquePointer?
    private typealias Free = @convention(c) (OpaquePointer) -> Void
    private typealias ProcessAudio = @convention(c) (OpaquePointer, UnsafePointer<Int16>, Int32,
                                                     UnsafeMutablePointer<UnsafePointer<CChar>?>) -> Int32
    private let library: UnsafeMutableRawPointer
    private let handle: OpaquePointer
    private let unload: Free
    private let open: Open
    private let close: Free
    private let process: ProcessAudio

    private init(_ contents: URL) throws {
        let root = contents.appendingPathComponent("Resources/Voice/EnglishVideo")
        let path = contents.appendingPathComponent("Frameworks/libvision-english.dylib").path
        guard ["encoder.onnx", "decoder.onnx", "joiner.onnx", "tokens.txt"].allSatisfy({
            FileManager.default.isReadableFile(atPath: root.appendingPathComponent($0).path)
        }), let lib = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { throw OfflineSpeech.Failure.unavailable }
        func resolve<T>(_ name: String, _ type: T.Type) throws -> T {
            guard let symbol = dlsym(lib, "vision_en_" + name) else { throw OfflineSpeech.Failure.unavailable }
            return unsafeBitCast(symbol, to: T.self)
        }
        do {
            let load = try resolve("load", Load.self)
            unload = try resolve("unload", Free.self)
            open = try resolve("open", Open.self)
            close = try resolve("close", Free.self)
            process = try resolve("process", ProcessAudio.self)
            guard let result = root.path.withCString({ load($0) }) else { throw OfflineSpeech.Failure.unavailable }
            handle = result
            library = lib
        } catch {
            dlclose(lib)
            throw error
        }
    }

    deinit { unload(handle); dlclose(library) }

    // Reuse only weights across playback sessions. Keep microphone models
    // independent. All model creation happens outside the capture queue.
    private static let setup = DispatchQueue(label: "vision.video.model", qos: .userInitiated)
    private static var loaded: (URL, EnglishVideoModel)?

    static func warm(_ contents: URL = OfflineSpeech.contents) {
        setup.async { _ = try? shared(contents) }
    }

    private static func shared(_ contents: URL) throws -> EnglishVideoModel {
        if let (url, model) = loaded, url == contents { return model }
        let model = try EnglishVideoModel(contents)
        loaded = (contents, model)
        return model
    }

    static func stream(contents: URL) throws -> VideoDecoder {
        try setup.sync {
            let model = try shared(contents)
            guard let handle = model.open(model.handle) else { throw OfflineSpeech.Failure.unavailable }
            let decoder = Decoder(model: model, handle: handle)
            // Supply a little leading context before the first live sample.
            // The first 1.28 s chunk then needs less real speech to decode.
            _ = try decoder.acceptVideo([Int16](repeating: 0, count: 10240), level: 0)
            return decoder
        }
    }

    private final class Decoder: VideoDecoder {
        let model: EnglishVideoModel
        let handle: OpaquePointer
        var last = ""

        init(model: EnglishVideoModel, handle: OpaquePointer) {
            self.model = model
            self.handle = handle
        }
        deinit { model.close(handle) }

        func acceptVideo(_ pcm: [Int16], level: CGFloat) throws -> SpeechStream.Update? {
            guard !pcm.isEmpty, pcm.count <= 16000 else { throw OfflineSpeech.Failure.invalidAudio }
            var output: UnsafePointer<CChar>?
            let status = pcm.withUnsafeBufferPointer {
                model.process(handle, $0.baseAddress!, Int32($0.count), &output)
            }
            guard status != 0 else { return nil }
            guard status > 0, let result = output else { throw OfflineSpeech.Failure.invalidAudio }
            var text = String(cString: result).trimmingCharacters(in: .whitespacesAndNewlines)
            if status == 2 {
                if text.isEmpty { text = last }
                last = ""
                return text.isEmpty ? nil : SpeechStream.Update(text: text, complete: true)
            }
            guard !text.isEmpty, text != last else { return nil }
            last = text
            return SpeechStream.Update(text: text, complete: false)
        }
    }
}
