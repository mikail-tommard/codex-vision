// Feed only synthetic audio into the bundled English recognizer and local
// translator at playback speed. No screen, system audio, microphone or CLI.
import AVFoundation
import Foundation

let contents = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let input = try AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments[2]))
precondition(input.processingFormat.channelCount == 1)
let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(input.length))!
try input.read(into: buffer)
let samples = buffer.floatChannelData![0]
let ratio = input.processingFormat.sampleRate / 16000
let audio = (0..<Int(Double(buffer.frameLength) / ratio)).map { i -> Int16 in
    let position = Double(i) * ratio, j = Int(position)
    let value = samples[j] + Float(position - Double(j)) * (samples[min(j+1, Int(buffer.frameLength)-1)] - samples[j])
    return Int16(max(-1, min(1, value)) * 32767)
}
precondition(audio.count > 16000)
let decoder = try EnglishVideoModel.stream(contents: contents)
let translator = LiveTranslation(contents: contents)
var transcript = PlaybackTranscript(language: "en-US")
var phrases = VideoPhrases()
var last = "", firstText: Double?, lastText: Double?
var ready = false
let monitor = CommandLine.arguments.contains("--monitor")
var completed = Set<Int>()
var labelCount = 0
var worstDecoderWait: Double = 0
var start = ProcessInfo.processInfo.systemUptime
func elapsed() -> Double { ProcessInfo.processInfo.systemUptime - start }
func tick(until seconds: Double) {
    while elapsed() < seconds {
        RunLoop.current.run(until: Date().addingTimeInterval(min(0.005, seconds - elapsed())))
    }
}
func render() {
    let output = translator.render(transcript, preview: true)
    if let final = output.lines.last, !final.draft && completed.insert(final.id).inserted {
        worstDecoderWait = max(worstDecoderWait, elapsed() - final.heardAt)
    }
    if !output.lines.isEmpty && output.readable != last {
        let t = elapsed()
        if firstText == nil { firstText = t }
        lastText = t
        last = output.readable
        print(String(format: "%5.2f RU", t), output.lines.last!.text, output.lines.last!.draft ? "…" : "")
    }
}
translator.onChange = { ready = true; render() }
translator.onLabel = { _, value in
    precondition(!value.isEmpty)
    labelCount += 1
}
translator.onFailure = { fatalError("Offline translator failed") }
translator.start(.toRussian)
while !ready && elapsed() < 12 { tick(until: elapsed() + 0.02) }
precondition(ready)
// The extended run covers expiration of the one-minute transcript while
// changing English label sets compete for the same translation helper.
let repeats = monitor ? 7 : 1
let clip = audio + [Int16](repeating: 0, count: 14400)
let inputSamples = (0..<(repeats-1)).flatMap { _ in clip } + audio
let seconds = Double(inputSamples.count) / 16000
let padded = inputSamples + [Int16](repeating: 0, count: 41600)
var scene = 0
start = ProcessInfo.processInfo.systemUptime
for offset in stride(from: 0, to: padded.count, by: 320) {
    let end = min(offset + 320, padded.count)
    tick(until: Double(end) / 16000)
    if monitor, offset < inputSamples.count, offset >= scene * 32000 {
        translator.setLabels(["Welcome to lesson \(scene)", "Next chapter \(scene+1)", "Open the exercise \(scene+1)"])
        scene += 1
        render()
    }
    if let update = try decoder.acceptVideo(Array(padded[offset..<end]), level: 1) {
        for line in phrases.receive(update) {
            print(String(format: "%5.2f EN", elapsed()), line.text, line.complete ? "" : "…")
            transcript.append(line.text, complete: line.complete, now: elapsed())
            render()
        }
    }
}
tick(until: seconds + 3.2)
precondition(firstText != nil && lastText != nil && !last.isEmpty)
if monitor {
    print(String(format: "received %d completed phrases and %d labels, longest final decode %.2fs",
                 completed.count, labelCount, worstDecoderWait))
    precondition(completed.count >= repeats * 2 && labelCount >= scene && last.contains("приложения"))
}
print(String(format: "audio %.2fs, first %.2fs, last %.2fs, tail %.2fs",
             seconds, firstText!, lastText!, lastText! - seconds))
translator.stop()
