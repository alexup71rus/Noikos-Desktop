import Foundation
import SwiftUI

struct MarkdownTableHeader: Equatable {
    enum ColumnAlignment: Equatable { case leading, center, trailing }

    let values: [String]
    let alignments: [ColumnAlignment]

    static func header(at index: Int, lines: [String]) -> MarkdownTableHeader? {
        guard index + 1 < lines.count, lines[index + 1].contains("-"),
              let headers = tableCells(lines[index]), let separators = tableCells(lines[index + 1]),
              !headers.isEmpty, headers.count == separators.count else { return nil }
        var alignments: [ColumnAlignment] = []
        for rule in separators {
            let left = rule.hasPrefix(":")
            let right = rule.hasSuffix(":")
            let dashes = rule.dropFirst(left ? 1 : 0).dropLast(right ? 1 : 0)
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            alignments.append(left && right ? .center : right ? .trailing : .leading)
        }
        return MarkdownTableHeader(values: headers, alignments: alignments)
    }

    private static func tableCells(_ line: String) -> [String]? {
        guard line.contains("|"), !line.hasPrefix("    "), !line.hasPrefix("\t") else { return nil }
        let line = line.trimmingCharacters(in: .whitespaces)
        var cells: [String] = []
        var cell = ""
        var separators = 0
        var delimiterAtEnd = false
        var activeCodeFence = 0
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            let nextIndex = line.index(after: index)
            if character == "\\", nextIndex < line.endIndex, line[nextIndex] == "|" {
                cell.append("|")
                delimiterAtEnd = false
                index = line.index(after: nextIndex)
            } else if activeCodeFence == 0, character == "\\", nextIndex < line.endIndex,
                      line[nextIndex] == "\\" || line[nextIndex] == "`" {
                cell += String(line[index...nextIndex])
                delimiterAtEnd = false
                index = line.index(after: nextIndex)
            } else if character == "`" {
                let count = line[index...].prefix(while: { $0 == "`" }).count
                let end = line.index(index, offsetBy: count)
                if activeCodeFence == count {
                    activeCodeFence = 0
                } else if activeCodeFence == 0 && hasClosingTickRun(line[end...], count: count) {
                    activeCodeFence = count
                }
                cell += String(line[index..<end])
                delimiterAtEnd = false
                index = end
            } else {
                if character == "|" && activeCodeFence == 0 {
                    cells.append(cell.trimmingCharacters(in: .whitespaces))
                    cell = ""
                    separators += 1
                    delimiterAtEnd = true
                } else {
                    cell.append(character)
                    delimiterAtEnd = false
                }
                index = nextIndex
            }
        }
        guard separators > 0 else { return nil }
        if !delimiterAtEnd { cells.append(cell.trimmingCharacters(in: .whitespaces)) }
        if line.hasPrefix("|") { cells.removeFirst() }
        return cells.isEmpty ? nil : cells
    }

    private static func hasClosingTickRun(_ line: Substring, count: Int) -> Bool {
        var ticks = 0
        for char in line {
            if char == "`" {
                ticks += 1
            } else {
                if ticks == count { return true }
                ticks = 0
            }
        }
        return ticks == count
    }
    func row(_ line: String) -> [String]? {
        guard let cells = Self.tableCells(line) else { return nil }
        return Array(cells.prefix(values.count)) + Array(repeating: "", count: max(0, values.count - cells.count))
    }

    func columnWidths(rows: [[String]], viewport: CGFloat, unit: CGFloat) -> [CGFloat] {
        let minimum = 10 * unit
        let preferred = values.indices.map { column in
            let length = rows.prefix(32).reduce(values[column].count) { max($0, $1[column].count) }
            return min(32 * unit, max(minimum, CGFloat(length + 3) * unit))
        }
        let preferredWidth = preferred.reduce(0, +)
        guard viewport > 0 else { return preferred }
        if viewport >= preferredWidth {
            let extra = (viewport - preferredWidth) / CGFloat(values.count)
            return preferred.map { $0 + extra }
        }
        let compactWidth = CGFloat(values.count) * minimum
        guard viewport >= compactWidth else { return preferred }
        let scale = (viewport - compactWidth) / (preferredWidth - compactWidth)
        return preferred.map { minimum + ($0 - minimum) * scale }
    }
}

struct MarkdownTableView: View {
    let header: MarkdownTableHeader
    let rows: [[String]]

    @State private var visibleWidth: CGFloat = 0
    @ScaledMetric(relativeTo: .footnote) private var characterWidth: CGFloat = 7

    var body: some View {
        let widths = header.columnWidths(rows: rows, viewport: visibleWidth, unit: characterWidth)
        ScrollView(.horizontal) {
            LazyVStack(alignment: .leading, spacing: 0) {
                MarkdownTableRow(values: header.values, widths: widths, alignments: header.alignments, header: true)
                    .equatable()
                    .background(.indigo.opacity(0.10))
                ForEach(rows.indices, id: \.self) { index in
                    Divider()
                    MarkdownTableRow(values: rows[index], widths: widths, alignments: header.alignments, header: false)
                        .equatable()
                        .background(index.isMultiple(of: 2) ? Color.clear : Color.secondary.opacity(0.045))
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .background(.secondary.opacity(0.036), in: .rect(cornerRadius: 13))
        .overlay {
            RoundedRectangle(cornerRadius: 13).strokeBorder(.secondary.opacity(0.16))
        }
        .clipShape(.rect(cornerRadius: 13))
        .defaultScrollAnchor(.leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { visibleWidth = $0 }
        .accessibilityLabel("Таблица")
    }
}

// Appending rows must not reparse inline Markdown in every earlier cell.
private struct MarkdownTableRow: View, Equatable {
    let values: [String]
    let widths: [CGFloat]
    let alignments: [MarkdownTableHeader.ColumnAlignment]
    let header: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(values.indices, id: \.self) { column in
                tableCellText(values[column])
                    .font(header ? .footnote.weight(.semibold) : .footnote)
                    .monospacedDigit()
                    .multilineTextAlignment(textAlignment(alignments[column]))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .frame(width: widths[column], alignment: frameAlignment(alignments[column]))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(header ? .isHeader : [])
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func textAlignment(_ alignment: MarkdownTableHeader.ColumnAlignment) -> TextAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private func frameAlignment(_ alignment: MarkdownTableHeader.ColumnAlignment) -> Alignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

private func tableCellText(_ value: String) -> some View {
    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    let content = (try? AttributedString(markdown: value, options: options)) ?? AttributedString(value)
    return Text(content).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
}

enum AnswerMarkdownBlock: Equatable {
    case text(String)
    case code(language: String, content: String)
    case table(MarkdownTableHeader, rows: [[String]])

    static func parse(_ source: String) -> [Self] {
        let cleaned = source.trimmingCharacters(in: .newlines)
        guard !cleaned.isEmpty else { return [] }
        guard source.contains("|") || source.contains("`") || source.contains("~") else { return [.text(cleaned)] }

        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var blocks: [Self] = []
        var index = 0
        var textStart = 0
        func flushText(until end: Int) {
            let text = lines[textStart..<end].joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !text.isEmpty { blocks.append(.text(text)) }
        }

        while index < lines.count {
            if let fence = Fence(lines[index]) {
                flushText(until: index)
                index += 1
                let first = index
                while index < lines.count && !fence.closes(lines[index]) { index += 1 }
                blocks.append(.code(language: fence.language, content: lines[first..<index].joined(separator: "\n")))
                if index < lines.count { index += 1 }
                textStart = index
            } else if !startsTextBlock(lines[index]), let header = MarkdownTableHeader.header(at: index, lines: lines) {
                flushText(until: index)
                index += 2
                var rows: [[String]] = []
                while index < lines.count, !startsTextBlock(lines[index]), Fence(lines[index]) == nil,
                      let row = header.row(lines[index]) {
                    rows.append(row)
                    index += 1
                }
                blocks.append(.table(header, rows: rows))
                textStart = index
            } else {
                index += 1
            }
        }

        if blocks.isEmpty { return [.text(cleaned)] }
        flushText(until: index)
        return blocks
    }

    private static func startsTextBlock(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix(">") { return true }
        let marker = trimmed.prefix(while: { $0 == "#" || $0 == "-" || $0 == "+" || $0 == "*" })
        return !marker.isEmpty && trimmed.dropFirst(marker.count).first?.isWhitespace == true
    }

    private struct Fence {
        let marker: Character
        let count: Int
        let language: String

        init?(_ line: String) {
            let padding = line.prefix(while: { $0 == " " }).count
            guard padding <= 3 else { return nil }
            let trimmed = line.dropFirst(padding)
            guard let marker = trimmed.first, marker == "`" || marker == "~" else { return nil }
            let count = trimmed.prefix(while: { $0 == marker }).count
            let info = trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces)
            guard count >= 3, marker != "`" || !info.contains(marker) else { return nil }
            self.marker = marker
            self.count = count
            self.language = String(info.prefix(while: { !$0.isWhitespace }).prefix(32))
        }

        func closes(_ line: String) -> Bool {
            let padding = line.prefix(while: { $0 == " " }).count
            guard padding <= 3 else { return false }
            let candidate = line.dropFirst(padding).trimmingCharacters(in: .whitespaces)
            return candidate.count >= count && candidate.allSatisfy { $0 == marker }
        }
    }
}
