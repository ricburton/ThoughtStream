import SwiftUI

struct MarkdownReply {
    struct Block: Identifiable {
        enum Style: Equatable {
            case prose, heading(Int), code, divider, tableRow(header: Bool)
        }

        let id: Int
        let style: Style
        let marker: String?
        let startsListItem: Bool
        let listDepth: Int
        let quoted: Bool
        var cells: [AttributedString]
    }

    let blocks: [Block]

    init(_ source: String, citations: [WebCitation] = []) {
        let options = AttributedString.MarkdownParsingOptions(appliesSourcePositionAttributes: !citations.isEmpty)
        var parsed = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
        if parsed.characters.isEmpty { parsed = AttributedString(source) }
        for run in parsed.runs {
            // Keep image alt text. Displaying a reply never requests remote assets.
            if run.imageURL != nil { parsed[run.range].imageURL = nil }
            if let url = run.link, !Self.isWebURL(url) { parsed[run.range].link = nil }
        }
        if !citations.isEmpty { Self.apply(citations, from: source, to: &parsed) }

        var result: [Block] = []
        var markedItems = Set<Int>()
        for (intent, range) in parsed.runs[\.presentationIntent] {
            let components = intent?.components ?? []
            var id = components.first?.identity ?? -(result.count + 1)
            var style = Block.Style.prose
            var marker: String?
            var startsListItem = false
            var depth = 0
            var quoted = false
            var tableColumn: Int?
            var tableWidth = 0
            for (index, component) in components.enumerated() {
                switch component.kind {
                case .header(let level): style = .heading(level)
                case .codeBlock: style = .code
                case .thematicBreak: style = .divider
                case .blockQuote: quoted = true
                case .tableCell(let column): tableColumn = column
                case .table(let columns): tableWidth = columns.count
                case .tableHeaderRow: id = component.identity; style = .tableRow(header: true)
                case .tableRow: id = component.identity; style = .tableRow(header: false)
                case .listItem(let ordinal):
                    depth += 1
                    if depth == 1 {
                        marker = components.dropFirst(index + 1).first?.kind == .orderedList ? "\(ordinal)." : "•"
                        startsListItem = markedItems.insert(component.identity).inserted
                    }
                default: break
                }
            }
            if result.last?.id != id {
                result.append(Block(id: id, style: style, marker: marker, startsListItem: startsListItem,
                                    listDepth: depth, quoted: quoted,
                                    cells: Array(repeating: AttributedString(), count: max(1, tableWidth))))
            }
            result[result.count - 1].cells[tableColumn ?? 0] = AttributedString(parsed[range])
        }
        blocks = result
    }

    private static func isWebURL(_ url: URL) -> Bool {
        ["https", "http"].contains(url.scheme?.lowercased()) && url.host?.isEmpty == false
    }

    // Convert source locations to UTF-16 once. Markdown removes delimiters, so the
    // provider's Unicode-scalar offsets cannot be used as offsets in the rendered text.
    private struct Span {
        let source: NSRange
        let output: NSRange
        let verbatim: Bool
        let intent: PresentationIntent?
    }

    private static func apply(_ citations: [WebCitation], from source: String, to text: inout AttributedString) {
        let raw = source as NSString
        var offsets = [0]
        for scalar in source.unicodeScalars { offsets.append(offsets[offsets.count - 1] + scalar.utf16.count) }
        var spans = text.runs.compactMap { run -> Span? in
            guard let position = run.markdownSourcePosition, let indices = Range<String.Index>(position, in: source) else { return nil }
            let sourceRange = NSRange(indices, in: source)
            let printed = String(text[run.range].characters)
            let exact = raw.range(of: printed, options: .literal, range: sourceRange)
            return Span(source: exact.location == NSNotFound ? sourceRange : exact,
                        output: NSRange(run.range, in: text), verbatim: exact.location != NSNotFound,
                        intent: run.presentationIntent)
        }
        if spans.isEmpty, String(text.characters) == source {
            let whole = NSRange(location: 0, length: raw.length)
            spans = [Span(source: whole, output: whole, verbatim: true, intent: nil)]
        }

        var labels: [(offset: Int, text: AttributedString)] = []
        for citation in citations where isWebURL(citation.url) {
            let start = offsets[min(max(0, citation.start), offsets.count - 1)]
            let end = offsets[min(max(0, citation.end), offsets.count - 1)]
            let cited = NSRange(location: start, length: max(0, end - start))
            var linked = false
            for span in spans {
                let overlap = NSIntersectionRange(cited, span.source)
                guard overlap.length > 0 else { continue }
                let visible: NSRange
                if span.verbatim {
                    visible = NSRange(location: span.output.location + overlap.location - span.source.location, length: overlap.length)
                } else if overlap == span.source {
                    visible = span.output
                } else { continue }
                guard let range = Range(visible, in: text) else { continue }
                // Preserve an explicit Markdown destination when a provider cites the same words.
                for run in text[range].runs where run.link == nil || run.link == citation.url {
                    text[run.range].link = citation.url
                    linked = true
                }
            }
            if linked { continue }
            // Point citations, references covering syntax only, and overlapping destinations
            // get visible source labels anchored to the nearest preceding displayed text.
            let anchor = spans.last { $0.source.location < end }
            let offset = anchor.map { span in
                if span.verbatim { return span.output.location + min(end - span.source.location, span.output.length) }
                return NSMaxRange(span.output)
            } ?? 0
            var label = AttributedString(" [\(citation.title)]")
            label.link = citation.url
            label.presentationIntent = anchor?.intent ?? spans.first?.intent
            labels.append((offset, label))
        }
        // Insert right-to-left so earlier offsets still refer to the original rendering.
        for item in labels.reversed().sorted(by: { $0.offset > $1.offset }) {
            if let range = Range(NSRange(location: item.offset, length: 0), in: text) {
                text.insert(item.text, at: range.lowerBound)
            }
        }
    }
}

struct MarkdownReplyView: View, Equatable {
    let source: String
    let citations: [WebCitation]
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 7 : 10) {
            ForEach(MarkdownReply(source, citations: citations).blocks) { block in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let marker = block.marker {
                        Text(verbatim: marker).monospacedDigit()
                            .opacity(block.startsListItem ? 1 : 0)
                            .accessibilityHidden(!block.startsListItem)
                    }
                    content(block)
                }
                .padding(.leading, CGFloat(max(0, block.listDepth - 1)) * 12 + (block.quoted ? 10 : 0))
                .overlay(alignment: .leading) {
                    if block.quoted { Capsule().fill(.tertiary).frame(width: 2) }
                }
            }
        }
        .font(compact ? .subheadline : .body)
        .lineSpacing(3)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func content(_ block: MarkdownReply.Block) -> some View {
        switch block.style {
        case .prose:
            Text(block.cells[0])
        case .heading(let level):
            Text(block.cells[0])
                .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                .accessibilityAddTraits(.isHeader)
        case .code:
            Text(block.cells[0])
                .font((compact ? Font.caption : .callout).monospaced())
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
        case .divider:
            Divider()
        case .tableRow(let header):
            HStack(alignment: .top, spacing: 8) {
                ForEach(block.cells.indices, id: \.self) { index in
                    Text(block.cells[index]).fontWeight(header ? .semibold : .regular)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}
