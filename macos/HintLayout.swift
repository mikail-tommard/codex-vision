import AppKit

enum HintChange: Equatable {
    case pin(Bool), color(String), size(String), side(String)

    static func parse(_ raw: String) -> HintChange? {
        guard raw.utf8.count <= 160 else { return nil }
        let phrase = raw.lowercased().replacingOccurrences(of: "ё", with: "е")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!")))
        switch phrase {
        case "закрепи подсказку", "оставь подсказку", "закрепи эту подсказку", "pin hint": return .pin(true)
        case "открепи подсказку", "открепи эту подсказку", "unpin hint": return .pin(false)
        case "увеличь подсказку", "сделай подсказку крупнее", "сделай подсказку больше": return .size("large")
        case "уменьши подсказку", "сделай подсказку меньше": return .size("small")
        case "сделай подсказку зеленой", "сделай фон подсказки зеленым": return .color("green")
        case "сделай подсказку синей": return .color("blue")
        case "сделай подсказку розовой": return .color("pink")
        case "сделай подсказку оранжевой": return .color("orange")
        case "сдвинь подсказку влево", "перемести подсказку влево": return .side("left")
        case "сдвинь подсказку вправо", "перемести подсказку вправо": return .side("right")
        case "подними подсказку", "перемести подсказку вверх": return .side("above")
        case "опусти подсказку", "перемести подсказку вниз": return .side("below")
        default: return nil
        }
    }
}

// All geometry here is in flipped, display-local points. Keep the target
// fixed even when a person changes the side or size of the explanation.
struct HintCallout {
    let index: Int
    let frame: NSRect
    let target: NSRect
    let text: NSAttributedString
    let swatch: String?
    let arrow: Bool
    let pinned: Bool

    private static let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]

    private static func content(_ hint: Hint) -> NSAttributedString {
        let fontSize: CGFloat = hint.size == "large" ? 18 : (hint.size == "small" ? 12 : 14)
        let text = NSMutableAttributedString()
        let title = hint.label ?? ""
        if !title.isEmpty {
            text.append(NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize + 0.5, weight: .semibold),
                .foregroundColor: Paint.ink
            ]))
        }
        if let detail = hint.detail, !detail.isEmpty {
            let style = NSMutableParagraphStyle()
            style.paragraphSpacingBefore = 4
            style.lineSpacing = 1.5
            text.append(NSAttributedString(string: (title.isEmpty ? "" : "\n") + detail, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .regular),
                .foregroundColor: Paint.ink.withAlphaComponent(0.9), .paragraphStyle: style
            ]))
        }
        return text
    }

    private static func position(_ size: NSSize, beside target: NSRect, side: String?,
                                 in area: NSRect, avoiding obstacles: [NSRect]) -> NSRect {
        let gap: CGFloat = 34
        let w = size.width, h = size.height
        let sides: [(String, CGFloat, CGFloat)] = [
            ("right", target.maxX + gap, target.midY - h / 2),
            ("left", target.minX - gap - w, target.midY - h / 2),
            ("below", target.midX - w / 2, target.maxY + gap),
            ("above", target.midX - w / 2, target.minY - gap - h)
        ]
        var best = NSRect.zero, cost = CGFloat.infinity
        for (rank, option) in sides.enumerated() {
            let (name, x, y) = option
            let horizontal = rank < 2
            let shift = horizontal ? h + 12 : w + 12
            for offset in [CGFloat(0), -shift, shift, -2 * shift, 2 * shift] {
                let left = x + (horizontal ? 0 : offset)
                let top = y + (horizontal ? offset : 0)
                let box = NSRect(x: max(area.minX, min(left, area.maxX - w)),
                                 y: max(area.minY, min(top, area.maxY - h)), width: w, height: h)
                var penalty = hypot(box.minX - left, box.minY - top) + abs(offset) * 0.45
                penalty += side == name ? -60 : CGFloat(rank)
                if box.intersects(target.insetBy(dx: -10, dy: -10)) { penalty += 100000 }
                for obstacle in obstacles where box.intersects(obstacle) {
                    let overlap = box.intersection(obstacle)
                    penalty += 1000 + overlap.width * overlap.height
                }
                if penalty < cost { best = box; cost = penalty }
            }
        }
        return best
    }

    static func layout(_ hints: [Hint], in bounds: NSRect, origin: NSPoint,
                       visible: NSRect? = nil, avoiding: [NSRect] = []) -> [HintCallout] {
        let area = (visible ?? bounds).intersection(bounds).insetBy(dx: 10, dy: 14)
        guard area.width >= 90, area.height >= 48 else { return [] }
        var obstacles = avoiding + hints.map {
            $0.extent.offsetBy(dx: -origin.x, dy: -origin.y).insetBy(dx: -9, dy: -9)
        }
        var result = [HintCallout]()
        for (index, hint) in hints.enumerated() {
            let point = NSPoint(x: hint.x - origin.x, y: hint.y - origin.y)
            guard bounds.contains(point) else { continue } // one label on its anchor display
            let text = content(hint)
            guard text.length > 0 else { continue }
            let pad: CGFloat = hint.pinned ? 46 : 28
            let limit = min(area.width - pad, hint.size == "large" ? 376 : 292)
            let measured = text.boundingRect(with: NSSize(width: limit, height: area.height - 18), options: options)
            let size = NSSize(width: min(area.width, ceil(measured.width) + pad + 1),
                              height: min(area.height, ceil(measured.height) + 18))
            let target = NSRect(origin: point, size: NSSize(width: max(1, hint.width ?? 1), height: max(1, hint.height ?? 1)))
            let frame = position(size, beside: target, side: hint.side, in: area, avoiding: obstacles)
            obstacles.append(frame.insetBy(dx: -9, dy: -9))
            result.append(HintCallout(index: index, frame: frame, target: target, text: text,
                                      swatch: hint.color, arrow: hint.kind == "note", pinned: hint.pinned))
        }
        return result
    }

    func drawLeader() {
        let center = NSPoint(x: target.midX, y: target.midY)
        let start = NSPoint(x: min(frame.maxX - 6, max(frame.minX + 6, center.x)),
                            y: min(frame.maxY - 6, max(frame.minY + 6, center.y)))
        let end = NSPoint(x: min(target.maxX, max(target.minX, start.x)), y: min(target.maxY, max(target.minY, start.y)))
        let length = hypot(end.x - start.x, end.y - start.y)
        guard length > 16 else { return }
        let angle = atan2(end.y - start.y, end.x - start.x)
        let tip = NSPoint(x: end.x - 6 * cos(angle), y: end.y - 6 * sin(angle))
        let path = NSBezierPath()
        path.lineCapStyle = .round
        path.move(to: start)
        path.line(to: tip)
        if arrow {
            for turn: CGFloat in [-0.56, 0.56] {
                path.move(to: tip)
                path.line(to: NSPoint(x: tip.x - 10 * cos(angle + turn), y: tip.y - 10 * sin(angle + turn)))
            }
        }
        path.lineWidth = arrow ? 5 : 4
        NSColor.white.withAlphaComponent(0.86).setStroke()
        path.stroke()
        path.lineWidth = arrow ? 2.8 : 2
        Paint.color(swatch).setStroke()
        path.stroke()
    }

    func drawBubble() {
        let color = Paint.color(swatch)
        let card = NSBezierPath(roundedRect: frame, xRadius: 13, yRadius: 13)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowColor = Paint.ink.withAlphaComponent(0.21)
        shadow.shadowBlurRadius = 9
        shadow.set()
        let tint: CGFloat = swatch == "green" ? 0.68 : 0.09
        (NSColor.white.blended(withFraction: tint, of: color) ?? .white).setFill()
        card.fill()
        NSGraphicsContext.restoreGraphicsState()
        color.withAlphaComponent(0.58).setStroke()
        card.lineWidth = 1.2
        card.stroke()
        var body = frame.insetBy(dx: 14, dy: 9)
        if pinned {
            body.size.width -= 18
            let icon = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Закреплено")
            icon?.draw(in: NSRect(x: frame.maxX - 24, y: frame.minY + 10, width: 12, height: 13))
        }
        text.draw(with: body, options: Self.options, context: nil)
    }
}
