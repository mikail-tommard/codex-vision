// Replay speech at microphone speed. Use the actual decoder and session pipe,
// without recording audio, opening the panel, sending input or calling Codex.
import AVFoundation
import AppKit

// Keep the window's event loop responsive while the parent decodes audio.
// The helper must never have to inspect an unrelated window to pass this test.
if CommandLine.arguments.last == "--window" {
    let application = NSApplication.shared
    application.setActivationPolicy(.regular)
    let top = NSScreen.screens.first!.frame.maxY
    let frame = NSRect(x: 100, y: top - 280, width: 440, height: 180)
    let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.setFrame(frame, display: true)
    window.title = "Codex Vision · Проверка задержки"
    let label = NSTextField(labelWithString: "Тестовое окно закроется автоматически")
    label.setFrameOrigin(NSPoint(x: 65, y: 72))
    window.contentView?.addSubview(label)
    window.makeKeyAndOrderFront(nil)
    application.activate(ignoringOtherApps: true)
    DispatchQueue.global().async {
        _ = readLine()
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }
    application.run()
    exit(0)
}

let app = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let contents = app.appendingPathComponent("Contents")
let samples = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let native = ProcessInfo.processInfo.environment["CODEX_VISION_NATIVE_WINDOW"] == "1"
let target = Process(), lifetime = Pipe()
if native {
    target.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    target.arguments = ["--window"]
    target.standardInput = lifetime
    try target.run()
}
defer { try? lifetime.fileHandleForWriting.close() }
let session = Session(appURL: app, executable: "")
let decoder = MicrophoneDecoder()
let voice = Voice()
func now() -> Double { ProcessInfo.processInfo.systemUptime }
func fail(_ reason: String) -> Never {
    fputs("FAIL: \(reason)\n", stderr)
    session.close()
    try? lifetime.fileHandleForWriting.close()
    exit(1)
}

var ready = false, done = false
var submitted = 0.0, marked = 0.0
session.receive = { event in
    switch event.type {
    case "local_ready":
        precondition(event.mode == "observe")
        ready = true
    case "tool": precondition(event.name == "local_center")
    case "marks":
        guard let mark = event.marks?.first, mark.kind == "pointer",
              mark.x == 320, mark.y == (native ? 190 : 240) else { fail("Unexpected window center") }
        marked = now()
    case "done":
        precondition(marked >= submitted && event.local_ms != nil)
        done = true
    case "ready", "error", "fatal", "frame": fail(event.text ?? event.type)
    default: break
    }
}
func waitFor(_ condition: () -> Bool) {
    let deadline = now() + 5
    while !condition() && now() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.005))
    }
    if !condition() { fail("Helper timed out") }
}
guard session.start(guide: true, mock: !native) else { fail("Missing helper") }
defer { session.close() }
waitFor { ready }
print("Window source: \(native ? "foreground" : "synthetic")")

func measure(_ name: String, token: Int) throws -> Double {
    let source = try AVAudioFile(forReading: samples.appendingPathComponent(name + ".aiff"))
    let format = source.processingFormat
    let rate = format.sampleRate
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(source.length))!
    try source.read(into: buffer)
    let input = buffer.floatChannelData![0]
    let length = Int(buffer.frameLength)
    // Fixed reference independent of the endpoint algorithm and buffer size.
    let step = Int(rate / 100)
    var end = 0
    for i in stride(from: 0, to: length, by: step) {
        let n = min(step, length - i)
        if Voice.level(input + i, count: n) > 0.10 { end = i + n }
    }
    precondition(end > 0)
    decoder.select(token)
    let stream = try decoder.stream(token, language: "ru-RU", rate: rate, rapid: true, contents: contents)!
    submitted = 0
    marked = 0
    done = false
    voice.onPhrase = { text in
        precondition(submitted == 0)
        submitted = now()
        if name == "center" {
            precondition(["покажи центр окна", "покажи центра окна"].contains(text))
            if native && NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
                fail("Test window lost focus")
            }
            session.submit(text, speed: "rapid", feed: true, quick: true, model: "", priority: false)
        } else {
            precondition(text == "что на экране")
        }
    }
    let start = now()
    for i in stride(from: 0, to: length + Int(rate), by: 1024) {
        let due = start + Double(i + 1024) / rate
        if due > now() { Thread.sleep(forTimeInterval: max(0, due - now())) }
        let count = max(0, min(1024, length - i))
        var pcm = [Int16]()
        var level: CGFloat = 0
        if count > 0 {
            pcm = SpeechStream.samples(input + i, count: count)
            level = Voice.level(input + i, count: count)
        }
        pcm += repeatElement(0, count: 1024 - count)
        if let result = try decoder.process(token, stream: stream, pcm: pcm, level: level, dictating: false) {
            voice.receiveOffline(result)
            if submitted > 0 { break }
        }
    }
    precondition(submitted > 0, "No final phrase")
    if name == "center" { waitFor { done } }
    let reference = start + Double(end) / rate
    precondition(submitted >= reference, "Command ended before the last audible syllable")
    let total = ((name == "center" ? marked : submitted) - reference) * 1000
    print(String(format: "%@ final %.1f ms", name, (submitted - reference) * 1000) +
          (name == "center" ? String(format: ", pointer %.1f ms", total) : ""))
    return total
}

for (index, name) in ["center", "screen-query"].enumerated() {
    var values = [Double]()
    for i in 0..<6 { values.append(try measure(name, token: index * 6 + i)) }
    if name == "center" && native { try lifetime.fileHandleForWriting.close() }
    print(String(format: "%@ warm median %.1f ms", name, values.dropFirst().sorted()[2]))
}
