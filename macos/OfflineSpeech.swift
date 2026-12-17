import AVFoundation
import Foundation

// The optional recognizer is loaded only from the signed app's Frameworks
// directory. No microphone data goes to a subprocess or temporary audio file.
final class OfflineSpeech {
    enum Failure: Error { case unavailable, invalidAudio }
    typealias Handle = OpaquePointer
    typealias Load = @convention(c) (UnsafePointer<CChar>) -> Handle?
    typealias Create = @convention(c) (Handle, Float) -> Handle?
    typealias Free = @convention(c) (Handle) -> Void
    typealias Accept = @convention(c) (Handle, UnsafePointer<Int16>, Int32) -> Int32
    typealias Output = @convention(c) (Handle) -> UnsafePointer<CChar>?
    private static let models = [
        "ru-RU": "Resources/Voice/vosk-model-small-ru-0.22",
        "en-US": "Resources/Voice/vosk-model-small-en-us-0.15"
    ]
    static var contents: URL { Bundle.main.bundleURL.appendingPathComponent("Contents") }
    static func available(_ language: String, contents: URL = contents) -> Bool {
        let fm = FileManager.default
        guard let model = models[language] else { return false }
        return fm.isReadableFile(atPath: contents.appendingPathComponent(model + "/am/final.mdl").path) &&
            fm.isReadableFile(atPath: contents.appendingPathComponent("Frameworks/libvosk.dylib").path)
    }

    private let library: UnsafeMutableRawPointer
    private let modelHandle: Handle
    private let releaseModel: Free
    private let create: Create
    fileprivate let release: Free
    fileprivate let accept: Accept
    fileprivate let partial, result, final: Output

    init(language: String = "ru-RU", contents: URL = OfflineSpeech.contents) throws {
        guard let model = Self.models[language] else { throw Failure.unavailable }
        let path = contents.appendingPathComponent("Frameworks/libvosk.dylib").path
        guard let lib = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { throw Failure.unavailable }
        func resolve<T>(_ name: String, _ type: T.Type) throws -> T {
            guard let symbol = dlsym(lib, "vosk_" + name) else { throw Failure.unavailable }
            return unsafeBitCast(symbol, to: T.self)
        }
        do {
            let mute = try resolve("set_log_level", (@convention(c) (Int32) -> Void).self)
            mute(-1)
            let load = try resolve("model_new", Load.self)
            releaseModel = try resolve("model_free", Free.self)
            create = try resolve("recognizer_new", Create.self)
            release = try resolve("recognizer_free", Free.self)
            accept = try resolve("recognizer_accept_waveform_s", Accept.self)
            partial = try resolve("recognizer_partial_result", Output.self)
            result = try resolve("recognizer_result", Output.self)
            final = try resolve("recognizer_final_result", Output.self)
            let modelPath = contents.appendingPathComponent(model).path
            guard let handle = modelPath.withCString({ load($0) }) else { throw Failure.unavailable }
            modelHandle = handle
            library = lib
        } catch {
            dlclose(lib)
            throw error
        }
    }

    deinit { releaseModel(modelHandle); dlclose(library) }

    func stream(rate: Double, rapid: Bool) throws -> SpeechStream {
        // This model explicitly permits downsampling from the hardware rate.
        guard rate >= 16000, rate <= 192000, let handle = create(modelHandle, Float(rate)) else {
            throw Failure.invalidAudio
        }
        return SpeechStream(model: self, handle: handle, rate: rate, rapid: rapid)
    }
}

// Only complete, read-only command phrases can use the shorter pause.
// Typing, switching apps, free-form speech and media use the usual endpoint.
enum CommandPause {
    static let shortSilence = 0.22
    static let shortStability = 0.08

    static func shortQuery(_ words: String) -> Bool {
        guard words.utf8.count <= 128 else { return false }
        switch words.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)) {
        case "покажи центр окна", "покажи центр этого окна", "покажи середину окна", "покажи центра окна",
             "покажи центра этого окна", "что видно на экране", "что на экране", "что сейчас на экране",
             "что ты видишь на экране", "что сейчас видно на экране", "что у меня на экране",
             "что в этом окне", "что видно в окне", "опиши экран", "опиши активное окно", "опиши это окно",
             "какие окна открыты", "покажи список окон", "какие у меня открыты окна", "какие окна ты видишь",
             "какие приложения открыты", "ты видишь vs code", "show window center", "show the center of the window",
             "list windows", "what windows are open", "what is on my screen", "what's on my screen",
             "describe my screen", "describe the active window": return true
        default: return false
        }
    }
}

// Estimate the room level only from sustained, nearly constant sound. A
// quiet speaker needs a lower threshold than a loud one. Never change the
// audio sent to the recognizer or use this detector on playback/dictation.
struct CommandActivity {
    private var low: CGFloat = 1
    private var high: CGFloat = 0
    private var duration = 0.0
    private var samples = 0
    private var background: CGFloat = 0
    private var peak: CGFloat = 0

    mutating func audible(_ level: CGFloat, seconds: Double) -> Bool {
        low = min(low, level)
        high = max(high, level)
        duration += seconds
        samples += 1
        if duration >= 0.24 && samples >= 3 {
            if low >= high * 0.75 && high < 0.20 { background = high }
            low = 1
            high = 0
            duration = 0
            samples = 0
        }
        background = min(background, level * 1.5)
        peak = max(peak, level)
        let threshold = max(background * 1.25, min(0.10, max(0.02, peak * 0.12)))
        return level > threshold
    }

    mutating func finish() { peak = 0 }
}

// One serial decoder per audio source. Feed the original audio duration
// into the end-of-phrase detector, independent of CPU speed and main-loop load.
final class SpeechStream {
    struct Update {
        let text: String
        let complete: Bool
    }
    private struct ResultText: Decodable { let partial, text: String? }
    private let model: OfflineSpeech
    private let handle: OfflineSpeech.Handle
    private let rate: Double
    private let pause: Double
    private var segmentDuration = 0.0
    private var spoken = false
    private var quiet = 0.0
    private var elapsed = 0.0
    private var last = ""
    private var stableFor = 0.0
    private var shortQuery = false
    private var activity = CommandActivity()

    fileprivate init(model: OfflineSpeech, handle: OfflineSpeech.Handle, rate: Double, rapid: Bool) {
        self.model = model
        self.handle = handle
        self.rate = rate
        self.pause = rapid ? 0.38 : 0.62
    }
    deinit { model.release(handle) }

    // At a cold start the Russian model can drop the first short word
    // when the first buffer already contains speech. Give Vosk a quiet
    // lead-in without advancing microphone pause or dictation timers.
    func primeMicrophone() throws {
        let silence = [Int16](repeating: 0, count: Int(rate / 4))
        let result = silence.withUnsafeBufferPointer { model.accept(handle, $0.baseAddress!, Int32($0.count)) }
        guard result >= 0 else { throw OfflineSpeech.Failure.invalidAudio }
    }

    func process(_ pcm: [Int16], level: CGFloat, segmentLimit: Double = .infinity,
                 waitForPause: Bool = false, command: Bool = false) throws -> Update? {
        guard !pcm.isEmpty, pcm.count <= 262144 else { throw OfflineSpeech.Failure.invalidAudio }
        let duration = Double(pcm.count) / rate
        let audible = command ? activity.audible(level, seconds: duration) : level > 0.10
        if audible { spoken = true; quiet = 0 }
        else { quiet += duration }
        elapsed += duration
        stableFor += duration
        segmentDuration += duration
        let end = pcm.withUnsafeBufferPointer { model.accept(handle, $0.baseAddress!, Int32($0.count)) }
        guard end >= 0 else { throw OfflineSpeech.Failure.invalidAudio }
        let boundary = segmentDuration >= segmentLimit && (!waitForPause || quiet >= 0.18 || segmentDuration >= 45)
        let rapidCommand = command && spoken && pause < 0.4
        let early = rapidCommand && shortQuery && stableFor >= CommandPause.shortStability && quiet >= CommandPause.shortSilence
        var complete = end == 1 || (spoken && quiet >= pause) || boundary
        // A final word can arrive during the pause. Poll more frequently only
        // while a new hypothesis still has time to qualify for an early end.
        let settling = rapidCommand && quiet >= 0.10 && quiet + CommandPause.shortStability < pause
        guard complete || early || elapsed > (settling ? 0.02 : 0.055) else { return nil }
        elapsed = 0
        func read(_ output: OfflineSpeech.Output) throws -> String {
            guard let ptr = output(handle) else { throw OfflineSpeech.Failure.invalidAudio }
            let value = try JSONDecoder().decode(ResultText.self, from: Data(bytes: ptr, count: strlen(ptr)))
            return (value.text ?? value.partial ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var text = try read(end == 1 ? model.result : (complete ? model.final : model.partial))
        // Check the newest buffer before committing a previously stable query.
        if early && !complete && text == last {
            text = try read(model.final)
            complete = true
        }
        if complete {
            activity.finish()
            segmentDuration = 0
            spoken = false
            quiet = 0
            let reset = !last.isEmpty
            last = ""
            shortQuery = false
            stableFor = 0
            if text.isEmpty && !reset { return nil }
        } else {
            if text.isEmpty { shortQuery = false; stableFor = 0; return nil }
            shortQuery = command && pause < 0.4 && CommandPause.shortQuery(text)
            guard text != last else { return nil }
            stableFor = 0
            last = text
        }
        return Update(text: text, complete: complete)
    }

    static func samples(_ input: UnsafePointer<Float>, count: Int) -> [Int16] {
        var pcm = [Int16](repeating: 0, count: count)
        for i in pcm.indices {
            let v = input[i]
            if v.isFinite { pcm[i] = Int16(max(-1, min(1, v)) * 32767) }
        }
        return pcm
    }
}
