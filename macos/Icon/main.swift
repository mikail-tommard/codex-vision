import AppKit

// Generate the bundle icon at each native resource scale.
let output = URL(fileURLWithPath: CommandLine.arguments[1])
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r, green: g, blue: b, alpha: a)
}

func render(_ pixels: Int) throws -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    ctx.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    let square = NSBezierPath(roundedRect: NSRect(x: 96, y: 96, width: 832, height: 832), xRadius: 193, yRadius: 193)
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -19)
    shadow.shadowBlurRadius = 30
    shadow.shadowColor = color(0, 0.1, 0.32, 0.28)
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    color(0.06, 0.3, 0.95).setFill()
    square.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [color(0.12, 0.28, 0.86), color(0.10, 0.56, 1), color(0.46, 0.93, 1)])!.draw(in: square, angle: 62)
    color(1,1,1,0.42).setStroke()
    square.lineWidth = 6
    square.stroke()
    let white = color(1,1,1,0.98)
    white.setStroke()
    for i in 0..<4 {
        let arc = NSBezierPath()
        arc.appendArc(withCenter: NSPoint(x: 512, y: 512), radius: 266,
                      startAngle: CGFloat(i * 90 + 12), endAngle: CGFloat(i * 90 + 78))
        arc.lineWidth = 52
        arc.lineCapStyle = .round
        arc.stroke()
    }
    let pointer = NSBezierPath()
    pointer.move(to: NSPoint(x: 378, y: 646))
    pointer.line(to: NSPoint(x: 662, y: 515))
    pointer.line(to: NSPoint(x: 531, y: 493))
    pointer.line(to: NSPoint(x: 509, y: 362))
    pointer.close()
    pointer.lineJoinStyle = .round
    pointer.lineWidth = 46
    white.setFill()
    pointer.fill()
    pointer.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

for pts in [16, 32, 128, 256, 512] {
    for scale in [1,2] {
        let suffix = scale == 1 ? "" : "@2x"
        try render(pts*scale).write(to: output.appendingPathComponent("icon_\(pts)x\(pts)\(suffix).png"))
    }
}
