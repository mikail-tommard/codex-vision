// An opt-in integration test. The AX query is restricted to our own child
// process. No screen captures, application activation or posted keyboard input.
import AppKit

func check(_ value: Bool, _ why: String) {
    if !value { fputs("FAIL: \(why)\n", stderr); exit(1) }
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let bounds = NSScreen.screens.first!.visibleFrame
let top = NSScreen.screens.first!.frame.maxY
let frame = NSRect(x: bounds.minX + 64, y: bounds.minY + 126, width: 540, height: 330)
let video = NSRect(x: 42, y: 82, width: 360, height: 204)
let target = video.offsetBy(dx: frame.minX, dy: frame.minY)
if CommandLine.arguments.last == "--fixture" {
    let win = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                      backing: .buffered, defer: false)
    win.sharingType = .none
    win.backgroundColor = .windowBackgroundColor
    win.title = "Vision placement test"
    let player = NSView(frame: video)
    player.wantsLayer = true
    player.layer?.backgroundColor = NSColor.black.cgColor
    player.setAccessibilityElement(true)
    player.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXVideo"))
    win.contentView?.addSubview(player)
    win.orderFrontRegardless()
    DispatchQueue.global().async {
        if readLine() == "move" {
            DispatchQueue.main.async {
                player.setFrameOrigin(NSPoint(x: video.minX + 72, y: video.minY - 44))
            }
        }
        _ = readLine()
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }
    app.run()
    exit(0)
}

func verify() throws {
    let child = Process(), input = Pipe()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["--fixture"]
    child.standardInput = input
    try child.run()
    defer {
        try? input.fileHandleForWriting.close()
        if child.isRunning { child.terminate() }
        child.waitUntilExit()
    }
    let deadline = Date().addingTimeInterval(6)
    var finder: VideoLocator?
    while finder == nil && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.1)
        finder = VideoLocator(application: NSRunningApplication(processIdentifier: child.processIdentifier))
    }
    guard let finder = finder else { throw Failure.unavailable }
    func match(_ expected: NSRect) -> Bool {
        let until = Date().addingTimeInterval(6)
        var found: NSRect?
        while Date() < until {
            // Deliberately point outside the video to exercise tree discovery.
            let pt = CGPoint(x: frame.maxX - 10, y: top - frame.midY)
            found = finder.locate(cursor: pt, primaryTop: top)
            if let result = found, result == expected {
                let anchor = SubtitleAnchor(position: .video, screen: bounds, pointer: .zero, player: result)
                let card = anchor.frame(for: NSSize(width: 290, height: 56), avoiding: .zero)
                let over = SubtitleAnchor(position: .overVideo, screen: bounds, pointer: .zero, player: result)
                    .frame(for: NSSize(width: 290, height: 56), avoiding: .zero)
                if card.maxY == expected.minY - 8 && card.midX == expected.midX &&
                    expected.contains(over) && over.midX == expected.midX && over.minY > expected.minY { return true }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        print("Fixture player", String(describing: found), "expected", expected)
        return false
    }
    guard match(target) else { throw Failure.missing }
    try input.fileHandleForWriting.write(contentsOf: Data("move\n".utf8))
    guard match(target.offsetBy(dx: 72, dy: -44)) else { throw Failure.notMoved }
    print("Both placements verified inside the player and 8 points below it, before and after movement")
}

enum Failure: Error { case unavailable, missing, notMoved }
do { try verify() } catch { check(false, "placement \(error)") }
