import AppKit

// Rebuild the attributes we actually display. Markdown never supplies AppKit
// attachments, executable actions, imported HTML or external resources.
enum ReplyContent: Equatable {
    case plain, warning, interrupted, answer(String), sources

    var hasHeader: Bool {
        switch self {
        case .answer, .sources: return true
        default: return false
        }
    }
}

struct ReplyMarkdown {
    let theme: ReplyTheme
    private var linkColor: NSColor { theme.link }
    private var secondary: NSColor { theme.secondary }
    private var line: NSColor { secondary.withAlphaComponent(0.25) }
    private var pale: NSColor {
        theme.paper.dark ? NSColor.white.withAlphaComponent(0.075) : NSColor(srgbRed: 0.92, green: 0.95, blue: 0.99, alpha: 1)
    }
    private var monospace: NSFont { .monospacedSystemFont(ofSize: 13 + theme.size.offset, weight: .regular) }

    func webLink(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.absoluteString.utf8.count <= 4096 else { return false }
        return true
    }

    private func linked(_ url: URL, in text: NSMutableAttributedString, range: NSRange) {
        guard webLink(url) else { return }
        text.addAttributes([.link: url, .toolTip: url.absoluteString, .foregroundColor: linkColor], range: range)
    }

    private func inline(_ source: String, font: NSFont, color: NSColor? = nil) -> NSMutableAttributedString {
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color ?? theme.text]
        guard source.contains(where: { "*_[`~\\<".contains($0) }),
              let parsed = try? AttributedString(markdown: source,
                  options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)),
              !parsed.characters.isEmpty else { return NSMutableAttributedString(string: source, attributes: base) }
        let text = NSMutableAttributedString()
        for run in parsed.runs {
            let value = String(parsed[run.range].characters)
            let traits = run.inlinePresentationIntent ?? []
            var style = base
            var emphasis = font
            if traits.contains(.stronglyEmphasized) {
                emphasis = .systemFont(ofSize: font.pointSize, weight: .semibold)
            }
            if traits.contains(.emphasized) {
                emphasis = NSFontManager.shared.convert(emphasis, toHaveTrait: .italicFontMask)
            }
            if traits.contains(.code) {
                emphasis = monospace
                style[.backgroundColor] = pale
            }
            if traits.contains(.strikethrough) { style[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            style[.font] = emphasis
            let part = NSMutableAttributedString(string: value, attributes: style)
            if let url = run.link { linked(url, in: part, range: NSRange(location: 0, length: part.length)) }
            text.append(part)
        }
        return text
    }

    // Pipes in code spans and escaped pipes belong to the cell.
    private func cells(_ line: String) -> [String]? {
        guard line.contains("|") else { return nil }
        var values = [String](), cell = "", escaped = false, inCode = false
        for char in line {
            if escaped {
                if char != "|" { cell.append("\\") }
                cell.append(char)
                escaped = false
            } else if char == "\\" {
                escaped = true
            } else if char == "`" {
                inCode.toggle()
                cell.append(char)
            } else if char == "|" && !inCode {
                values.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                cell.append(char)
            }
        }
        if escaped { cell.append("\\") }
        values.append(cell.trimmingCharacters(in: .whitespaces))
        if line.hasPrefix("|") { values.removeFirst() }
        if line.hasSuffix("|") && values.last == "" { values.removeLast() }
        return values
    }

    private func columns(_ line: String) -> [NSTextAlignment]? {
        guard let fields = cells(line), !fields.isEmpty else { return nil }
        var result = [NSTextAlignment]()
        for field in fields {
            var rule = field[...]
            let left = rule.first == ":"
            if left { rule = rule.dropFirst() }
            let right = rule.last == ":"
            if right { rule = rule.dropLast() }
            guard !rule.isEmpty && rule.allSatisfy({ $0 == "-" }) else { return nil }
            result.append(right ? (left ? .center : .right) : .left)
        }
        return result
    }

    // AppKit tables share one text storage with the prose, so text selection,
    // keyboard navigation and links work across paragraphs and cells.
    private func appendTable(_ rows: [[String]], align: [NSTextAlignment], width: CGFloat,
                                    to out: NSMutableAttributedString) {
        let cols = align.count
        let formatted = rows.enumerated().map { row, values in
            values.map { inline($0, font: .systemFont(ofSize: (row == 0 ? 13 : 14) + theme.size.offset,
                        weight: row == 0 ? .semibold : .regular), color: row == 0 ? secondary : theme.text) }
        }
        if width < CGFloat(cols) * 114 || (cols == 2 && width < 325) {
            // Narrow displays and wide tables still show each value with its own heading.
            if rows.count == 1 {
                let style = NSMutableParagraphStyle()
                style.paragraphSpacing = 6
                paragraph(inline(rows[0].joined(separator: "   "), font: .systemFont(ofSize: 13 + theme.size.offset, weight: .semibold),
                                 color: secondary), style: style, to: out)
                return
            }
            for cells in formatted.dropFirst() {
                for (i, value) in cells.enumerated() {
                    let field = NSMutableAttributedString(attributedString: formatted[0][i])
                    field.append(NSAttributedString(string: "   "))
                    field.append(value)
                    let style = NSMutableParagraphStyle()
                    style.paragraphSpacing = i == cols - 1 ? 12 : 4
                    paragraph(field, style: style, to: out)
                }
            }
            return
        }
        let table = NSTextTable()
        table.numberOfColumns = cols
        table.collapsesBorders = true
        table.layoutAlgorithm = .fixedLayoutAlgorithm
        table.setContentWidth(100, type: .percentageValueType)
        let measures: [CGFloat] = (0..<cols).map { col in
            let longest = formatted.prefix(16).map { $0[col].size().width }.max() ?? 0
            return min(width, max(80, ceil(longest) + 22))
        }
        let minimum = min(104, width / CGFloat(cols))
        let extra = max(0, width - minimum * CGFloat(cols))
        let needs = measures.map { max(0, $0 - minimum) }
        let total = needs.reduce(0, +)
        let widths = needs.map { v -> CGFloat in
            if total <= extra { return minimum + v + (extra - total) / CGFloat(cols) }
            return minimum + v * extra / total
        }
        for (row, fields) in formatted.enumerated() {
            for (col, value) in fields.enumerated() {
                let block = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1,
                                             startingColumn: col, columnSpan: 1)
                block.setContentWidth(100 * widths[col] / width, type: .percentageValueType)
                block.setWidth(9, type: .absoluteValueType, for: .padding)
                block.setWidth(0.65, type: .absoluteValueType, for: .border, edge: .maxY)
                block.setBorderColor(line)
                block.backgroundColor = row == 0 ? pale : NSColor.clear
                block.verticalAlignment = .middleAlignment
                let style = NSMutableParagraphStyle()
                style.textBlocks = [block]
                style.alignment = align[col]
                style.lineSpacing = 1.5
                paragraph(value, style: style, to: out)
            }
        }
    }

    private func paragraph(_ text: NSMutableAttributedString, style: NSParagraphStyle,
                                  to out: NSMutableAttributedString) {
        text.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 14)]))
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        out.append(text)
    }

    // TextKit draws block padding and borders for table blocks on macOS 13.
    private func insetBlock() -> NSTextTableBlock {
        let table = NSTextTable()
        table.numberOfColumns = 1
        table.layoutAlgorithm = .fixedLayoutAlgorithm
        table.setContentWidth(100, type: .percentageValueType)
        return NSTextTableBlock(table: table, startingRow: 0, rowSpan: 1, startingColumn: 0, columnSpan: 1)
    }

    private func textLine(_ line: String, gap: CGFloat, afterTable: Bool, to out: NSMutableAttributedString) {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = gap
        style.paragraphSpacingBefore = afterTable ? 11 : 0
        style.lineSpacing = 2.5
        var font = NSFont.systemFont(ofSize: 14.5 + theme.size.offset)
        var color = theme.text
        var body = line
        let hashes = line.prefix(while: { $0 == "#" }).count
        if (1...6).contains(hashes), line.dropFirst(hashes).first == " " {
            body = String(line.dropFirst(hashes+1))
            font = .systemFont(ofSize: (hashes == 1 ? 19 : (hashes == 2 ? 17 : 15)) + theme.size.offset, weight: .semibold)
            style.paragraphSpacing = 6
        } else if line.hasPrefix("> ") {
            body = String(line.dropFirst(2))
            color = secondary
            let quote = insetBlock()
            quote.setWidth(2, type: .absoluteValueType, for: .border, edge: .minX)
            quote.setBorderColor(theme.link.withAlphaComponent(0.55))
            quote.setWidth(10, type: .absoluteValueType, for: .padding, edge: .minX)
            style.textBlocks = [quote]
        } else if ["- ", "* ", "+ "].contains(where: line.hasPrefix) {
            body = "•   " + String(line.dropFirst(2))
            style.headIndent = ("•   " as NSString).size(withAttributes: [.font: font]).width
        } else {
            let digits = line.prefix(while: { $0.isNumber }).count
            let tail = line.dropFirst(digits)
            if (1...9).contains(digits) && (tail.hasPrefix(". ") || tail.hasPrefix(") ")) {
                let prefix = String(line.prefix(digits+2))
                style.headIndent = (prefix as NSString).size(withAttributes: [.font: font]).width
            }
        }
        let styled = inline(body, font: font, color: color)
        if body.hasPrefix("• ") && styled.length > 0 {
            styled.addAttribute(.foregroundColor, value: theme.link, range: NSRange(location: 0, length: 1))
        }
        paragraph(styled, style: style, to: out)
    }

    private func plain(_ message: String, kind: ReplyContent) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2.5
        let color = kind == .warning ? NSColor(srgbRed: 0.67, green: 0.11, blue: 0.13, alpha: 1) : theme.text
        let text = NSMutableAttributedString(string: message, attributes: [.font: NSFont.systemFont(ofSize: 14),
                                            .foregroundColor: color, .paragraphStyle: style])
        // The isolated verification helper supplies its own checked sources.
        // Never introduce new links by interpreting quotes or window names.
        if kind == .sources {
            var offset = 0
            for line in message.components(separatedBy: "\n") {
                let count = line.utf16.count
                if line.hasPrefix("https://"), !line.contains(where: { $0.isWhitespace }), let url = URL(string: line) {
                    linked(url, in: text, range: NSRange(location: offset, length: count))
                }
                offset += count + 1
            }
        }
        return text
    }

    // While receiving a long URL, display its label immediately and avoid
    // pushing the rest of the answer around with fragments of the address.
    private func partial(_ line: String) -> String {
        if let end = line.range(of: "](", options: .backwards),
           !line[end.upperBound...].contains(")"),
           let start = line[..<end.lowerBound].lastIndex(of: "[") {
            return String(line[..<start]) + String(line[line.index(after: start)..<end.lowerBound])
        }
        return line
    }

    static func render(_ message: String, kind: ReplyContent, width: CGFloat,
                       streaming: Bool = false, theme: ReplyTheme = ReplyTheme()) -> NSAttributedString {
        ReplyMarkdown(theme: theme).document(message, kind: kind, width: width, streaming: streaming)
    }

    private func document(_ message: String, kind: ReplyContent, width: CGFloat, streaming: Bool) -> NSAttributedString {
        guard case .answer = kind, width > 0 else { return plain(message, kind: kind) }
        let lines = message.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var trimmed = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        if streaming, let last = trimmed.indices.last { trimmed[last] = partial(trimmed[last]) }
        let out = NSMutableAttributedString()
        var i = 0, afterTable = false
        while i < lines.count {
            let line = trimmed[i]
            i += 1
            if line.isEmpty { continue }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                let fence = String(line.prefix(3))
                let begin = i
                while i < lines.count && !trimmed[i].hasPrefix(fence) { i += 1 }
                let code = lines[begin..<i].joined(separator: "\n")
                if i < lines.count { i += 1 }
                let style = NSMutableParagraphStyle()
                style.lineSpacing = 2
                let block = insetBlock()
                block.backgroundColor = pale
                block.setWidth(10, type: .absoluteValueType, for: .padding)
                style.textBlocks = [block]
                paragraph(NSMutableAttributedString(string: code, attributes: [.font: monospace, .foregroundColor: theme.text]),
                          style: style, to: out)
                afterTable = true
                continue
            }
            if streaming && line.hasPrefix("|") && (i == lines.count ||
                (i == lines.count - 1 && trimmed[i].allSatisfy({ "|: -".contains($0) }))),
               let header = cells(line), !header.isEmpty {
                // The separator row often arrives in a later delta.
                appendTable([header], align: Array(repeating: .left, count: header.count), width: width, to: out)
                afterTable = true
                break
            }
            if i < lines.count, let align = columns(trimmed[i]), let header = cells(line), header.count == align.count {
                i += 1
                var rows = [header]
                while i < lines.count, var row = cells(trimmed[i]), !row.isEmpty {
                    if row.count != align.count {
                        guard row.count < align.count && streaming && i == lines.count-1 else { break }
                        row += Array(repeating: "", count: align.count - row.count)
                    }
                    rows.append(row)
                    i += 1
                }
                appendTable(rows, align: align, width: width, to: out)
                afterTable = true
                continue
            }
            let gap: CGFloat = i < lines.count && trimmed[i].isEmpty ? 11 : 4
            textLine(line, gap: gap, afterTable: afterTable, to: out)
            afterTable = false
        }
        if out.length > 0 && !afterTable { out.deleteCharacters(in: NSRange(location: out.length-1, length: 1)) }
        return out
    }
}
