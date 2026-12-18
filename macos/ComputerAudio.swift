import AVFoundation
import CoreMedia
import ScreenCaptureKit

// One audio output for the whole Mac, regardless of the number of displays.
// This is independent of the microphone tap and never dispatches commands.
final class ComputerAudio {
    enum State { case off, starting, listening }
    private(set) var state: State = .off { didSet { onState(state) } }
    private var generation = 0
    private var source: ComputerAudioSource?
    var echoReference: PlaybackEcho? { state == .listening ? source?.echo : nil }
    private var timeout: Timer?
    private var expiry: Timer?
    private var history: PlaybackTranscript?
    private var phrases = VideoPhrases()
    var onState: (State) -> Void = { _ in }
    var onProblem: (String) -> Void = { _ in }
    var onChange: () -> Void = {}

    var current: PlaybackTranscript? {
        guard state == .listening else { return nil }
        history?.expire(now: ProcessInfo.processInfo.systemUptime)
        return history
    }

    // Only the native fixture passes an explicit application PID. In that case
    // absence of the fixture must never fall back to capturing other apps.
    func start(language: String, contents: URL = OfflineSpeech.contents, onlyApplication: pid_t? = nil) {
        guard state == .off else { return }
        guard OfflineSpeech.available(language, contents: contents) else {
            onProblem("Нет локальной модели для этого языка. Соберите панель с --offline-speech.")
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            onProblem("Разрешите Codex Vision запись экрана в настройках macOS.")
            return
        }
        generation &+= 1
        let token = generation
        history = PlaybackTranscript(language: language)
        phrases = VideoPhrases()
        state = .starting
        timeout = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
            self?.fail(token, "Не удалось подключить звук компьютера. Проверьте разрешение на запись экрана.")
        }
        if language == "en-US" { EnglishVideoModel.warm(contents) }
        connect(language, contents: contents, token: token, onlyApplication: onlyApplication)
    }

    private func connect(_ language: String, contents: URL, token: Int, onlyApplication: pid_t?) {
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { [weak self] content, _ in
            DispatchQueue.main.async {
                guard let self = self, self.generation == token else { return }
                guard let content = content,
                      let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                    self.fail(token, "macOS не предоставила доступ к звуку компьютера.")
                    return
                }
                let filter: SCContentFilter
                if let id = onlyApplication {
                    let apps = content.applications.filter { $0.processID == id }
                    guard apps.count == 1 else {
                        self.fail(token, "Тестовый источник звука недоступен.")
                        return
                    }
                    filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
                } else {
                    filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
                }
                let tap = ComputerAudioSource()
                self.source = tap
                tap.onReady = { [weak self] in
                    guard let self = self, self.generation == token else { return }
                    self.timeout?.invalidate()
                    self.timeout = nil
                    self.expiry = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                        guard let self = self else { return }
                        let before = self.history?.lines.count
                        self.history?.expire(now: ProcessInfo.processInfo.systemUptime)
                        if self.history?.lines.count != before { self.onChange() }
                    }
                    self.state = .listening
                }
                tap.onText = { [weak self] update in
                    guard let self = self, self.generation == token else { return }
                    for part in self.phrases.receive(update) {
                        self.history?.append(part.text, complete: part.complete, now: ProcessInfo.processInfo.systemUptime)
                        self.onChange()
                    }
                }
                tap.onProblem = { [weak self] problem in self?.fail(token, problem) }
                tap.start(filter, language: language, contents: contents)
            }
        }
    }

    private func fail(_ token: Int, _ problem: String) {
        guard generation == token else { return }
        stop()
        onProblem(problem)
    }

    func stop() {
        guard state != .off else { return }
        generation &+= 1
        timeout?.invalidate()
        timeout = nil
        expiry?.invalidate()
        expiry = nil
        source?.stop()
        source = nil
        history = nil
        phrases = VideoPhrases()
        state = .off
    }
}

private final class ComputerAudioSource: NSObject, SCStreamDelegate, SCStreamOutput {
    let echo = PlaybackEcho()
    private var decoder: VideoDecoder?
    private var stream: SCStream?
    private let capture = DispatchQueue(label: "vision.playback.capture", qos: .userInitiated)
    // The English decoder emits chunks with lookahead. Give it enough
    // trailing silence to finish the last word when a player pauses.
    private static let tail = 41600
    private var silentSamples = ComputerAudioSource.tail
    private var lastBuffer = 0.0
    private var flush: DispatchSourceTimer?
    private let decode = DispatchQueue(label: "vision.playback.recognition", qos: .userInitiated)
    private let lock = NSLock()
    // Capture starts immediately during a cold load. Bound startup audio to
    // ten seconds, then return to the ordinary one-second backlog limit.
    private var queued = 0
    private var warming = true
    private var modelReady = false
    private var stopped = false
    private var started = false
    var onReady: () -> Void = {}
    var onText: (SpeechStream.Update) -> Void = { _ in }
    var onProblem: (String) -> Void = { _ in }

    func start(_ filter: SCContentFilter, language: String, contents: URL) {
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 16000
        config.channelCount = 1
        // No screen output is registered here. The Go producer owns video.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: capture)
        } catch {
            onProblem("Не удалось подключить канал звука macOS.")
            return
        }
        self.stream = stream
        decode.async { [weak self] in
            guard let self = self else { return }
            do {
                if language == "en-US", let english = try? EnglishVideoModel.stream(contents: contents) {
                    self.decoder = english
                } else {
                    self.decoder = try OfflineSpeech(language: language, contents: contents).stream(rate: 16000, rapid: false)
                }
                DispatchQueue.main.async {
                    self.modelReady = true
                    if self.stream != nil && self.started { self.onReady() }
                }
            } catch {
                DispatchQueue.main.async { self.onProblem("Не удалось загрузить модель распознавания речи.") }
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: capture)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.flushIfPaused() }
        flush = timer
        timer.resume()
        stream.startCapture { [self] error in
            DispatchQueue.main.async {
                self.started = true
                if self.stream == nil {
                    self.detach(stream)
                } else if error != nil {
                    self.onProblem("macOS не запустила захват звука. Проверьте разрешение на запись экрана.")
                } else if self.modelReady {
                    self.onReady()
                }
            }
        }
    }

    private func detach(_ stream: SCStream) {
        stream.stopCapture { [self] _ in
            try? stream.removeStreamOutput(self, type: .audio)
        }
    }

    func stop() {
        echo.close()
        lock.lock()
        stopped = true
        lock.unlock()
        flush?.cancel()
        flush = nil
        let old = stream
        stream = nil
        if let old = old, started { detach(old) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.onProblem("Захват звука прервался. Включите его заново.") }
    }

    // ScreenCaptureKit supplies a single Float32 PCM channel at the requested
    // rate. Copy while the CMBlockBuffer is retained, never hold sample buffers.
    private func samples(_ sample: CMSampleBuffer) -> ([Int16], CGFloat)? {
        let count = CMSampleBufferGetNumSamples(sample)
        guard count > 0, count <= 16000,
              let format = CMSampleBufferGetFormatDescription(sample),
              let desc = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              desc.mFormatID == kAudioFormatLinearPCM,
              desc.mChannelsPerFrame == 1, desc.mSampleRate == 16000,
              desc.mBitsPerChannel == 32, desc.mBytesPerFrame == 4,
              desc.mFormatFlags & kAudioFormatFlagIsFloat != 0 else { return nil }
        var buffers = AudioBufferList()
        var owner: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample,
            bufferListSizeNeededOut: nil, bufferListOut: &buffers,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment), blockBufferOut: &owner)
        guard status == noErr, buffers.mNumberBuffers == 1,
              Int(buffers.mBuffers.mDataByteSize) >= count * MemoryLayout<Float>.size,
              let data = buffers.mBuffers.mData else { return nil }
        return withExtendedLifetime(owner) {
            let input = data.assumingMemoryBound(to: Float.self)
            let level = Voice.level(input, count: count)
            // Some output devices continue to deliver zeroes on pause.
            // Keep enough silence to finish a word, then idle the decoder.
            if level == 0 {
                if silentSamples >= Self.tail { return ([], 0) }
                silentSamples += count
            } else {
                silentSamples = 0
            }
            return (SpeechStream.samples(input, count: count), level)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, CMSampleBufferIsValid(sample), CMSampleBufferDataIsReady(sample),
              CMSampleBufferGetNumSamples(sample) > 0 else { return }
        lock.lock()
        if stopped { lock.unlock(); return }
        let count = CMSampleBufferGetNumSamples(sample)
        guard count <= (warming ? 160000 : 16000) - queued else {
            stopped = true
            lock.unlock()
            DispatchQueue.main.async { [weak self] in self?.onProblem("Mac не успевает распознавать звук. Включите его заново.") }
            return
        }
        queued += count
        lock.unlock()
        lastBuffer = ProcessInfo.processInfo.systemUptime
        guard let (pcm, level) = samples(sample) else {
            lock.lock()
            stopped = true
            lock.unlock()
            DispatchQueue.main.async { [weak self] in self?.onProblem("Формат звука macOS не поддерживается.") }
            return
        }
        if pcm.isEmpty {
            lock.lock()
            queued -= count
            lock.unlock()
            return
        }
        echo.append(pcm, now: lastBuffer)
        enqueue(pcm, level: level, count: count)
    }

    // Some devices stop sending buffers altogether on pause. Drain the
    // decoder once without storing audio, polling the player or using a mic.
    private func flushIfPaused() {
        guard silentSamples < Self.tail, ProcessInfo.processInfo.systemUptime - lastBuffer > 0.55 else { return }
        while silentSamples < Self.tail {
            let count = min(Self.tail - silentSamples, 1600)
            silentSamples += count
            enqueue([Int16](repeating: 0, count: count), level: 0, count: 0)
        }
    }

    private func enqueue(_ pcm: [Int16], level: CGFloat, count: Int) {
        decode.async { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            self.queued -= count
            if self.decoder != nil && self.queued < 8000 { self.warming = false }
            let cancelled = self.stopped
            self.lock.unlock()
            guard !cancelled else { return }
            do {
                if let change = try self.decoder?.acceptVideo(pcm, level: level) {
                    DispatchQueue.main.async { [weak self] in self?.onText(change) }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in self?.onProblem("Распознавание звука компьютера прервалось.") }
            }
        }
    }
}
