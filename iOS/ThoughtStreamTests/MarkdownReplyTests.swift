import XCTest
@testable import ThoughtStream

final class MarkdownReplyTests: XCTestCase {
    func testBlocksAndInlineFormatting() throws {
        let reply = MarkdownReply("""
        # Heading

        A **bold** word, *emphasis*, and `inline code`.

        1. First
           - Nested
        2. Second

        > Quoted paragraph

        ```swift
        let message = "**literal**"
        ```
        """)
        XCTAssertEqual(reply.blocks.map(\.style), [.heading(1), .prose, .prose, .prose, .prose, .prose, .code])
        XCTAssertEqual(reply.blocks.compactMap(\.marker), ["1.", "•", "2."])
        XCTAssertEqual(reply.blocks[3].listDepth, 2)
        XCTAssertTrue(reply.blocks[5].quoted)
        let inline = reply.blocks[1].cells[0]
        for (word, intent) in [("bold", InlinePresentationIntent.stronglyEmphasized),
                               ("emphasis", .emphasized), ("inline code", .code)] {
            let range = try XCTUnwrap(inline.range(of: word))
            XCTAssertTrue(inline[range].inlinePresentationIntent?.contains(intent) == true)
        }
        XCTAssertEqual(String(reply.blocks[6].cells[0].characters), "let message = \"**literal**\"\n")
        let partial = MarkdownReply("```swift\n  first\n  partial")
        XCTAssertEqual(partial.blocks.first?.style, .code)
        XCTAssertEqual(String(partial.blocks[0].cells[0].characters), "  first\n  partial\n")
        let item = MarkdownReply("12. First paragraph\n\n    Continued paragraph")
        XCTAssertEqual(item.blocks.map(\.marker), ["12.", "12."])
        XCTAssertEqual(item.blocks.map(\.startsListItem), [true, false])
    }

    func testOnlyWebLinksAreInteractiveAndCodeRemainsLiteral() throws {
        let reply = MarkdownReply("""
        [Docs](https://example.com/docs) or https://example.org/news. Also www.example.org.
        [Local](file:///private/example) [Action](custom://open) [Relative](/path)
        ![Picture](https://example.com/image.png) and `https://example.net/code`

        ```
        https://example.net/fenced
        ```
        """)
        let text = try XCTUnwrap(reply.blocks.first?.cells.first)
        XCTAssertEqual(text.runs.compactMap(\.link).map(\.absoluteString),
                       ["https://example.com/docs", "https://example.org/news", "http://www.example.org"])
        XCTAssertFalse(text.runs.contains { $0.imageURL != nil })
        XCTAssertTrue(String(text.characters).contains("Picture"))
        XCTAssertFalse(try XCTUnwrap(reply.blocks.last?.cells.first).runs.contains { $0.link != nil })
    }

    func testTableRetainsEmptyColumns() {
        let reply = MarkdownReply("""
        | A | B | C |
        |---|---|---|
        | X |   | Z |
        |   | Y |   |
        """)
        XCTAssertEqual(reply.blocks.map(\.style), [.tableRow(header: true), .tableRow(header: false), .tableRow(header: false)])
        XCTAssertEqual(reply.blocks.map { $0.cells.map { String($0.characters) } },
                       [["A", "B", "C"], ["X", "", "Z"], ["", "Y", ""]])
    }

    func testCitationInsideLinkDestinationKeepsBothSourcesAtTheLink() throws {
        let source = "👩🏽‍💻 [Guide](https://example.com/path) follows."
        let destination = try XCTUnwrap(source.range(of: "https://example.com/path"))
        let start = source.unicodeScalars.distance(from: source.startIndex, to: destination.lowerBound)
        let end = source.unicodeScalars.distance(from: source.startIndex, to: destination.upperBound)
        let citation = try XCTUnwrap(WebCitation(source: ["url": "https://source.example/guide", "title": "Source"],
                                                 start: start, end: end))
        let text = try XCTUnwrap(MarkdownReply(source, citations: [citation]).blocks.first?.cells.first)
        XCTAssertEqual(String(text.characters), "👩🏽‍💻 Guide [Source] follows.")
        XCTAssertEqual(text.runs.compactMap(\.link).map(\.absoluteString), ["https://example.com/path", "https://source.example/guide"])
    }

    func testUnicodeCitationOffsetsSurviveMarkdownAndCoexistWithExplicitLinks() throws {
        let source = "😀 e\u{301} **the result** at [docs](https://example.com/docs)."
        let word = try XCTUnwrap(source.range(of: "result"))
        let start = source.unicodeScalars.distance(from: source.startIndex, to: word.lowerBound)
        let end = source.unicodeScalars.distance(from: source.startIndex, to: word.upperBound)
        let range = try XCTUnwrap(WebCitation(source: ["url": "https://source.example/result"],
                                              start: start, end: end))
        let point = try XCTUnwrap(WebCitation(source: ["url": "https://source.example/report", "title": "Report"],
                                              start: source.unicodeScalars.count, end: source.unicodeScalars.count))
        let reply = MarkdownReply(source, citations: [range, point])
        let text = try XCTUnwrap(reply.blocks.first?.cells.first)
        XCTAssertEqual(String(text.characters), "😀 e\u{301} the result at docs. [Report]")
        XCTAssertEqual(text.runs.filter { $0.link != nil }.map { String(text[$0.range].characters) },
                       ["result", "docs", " [Report]"])
        XCTAssertEqual(text[try XCTUnwrap(text.range(of: "result"))].link, range.url)
        XCTAssertEqual(text[try XCTUnwrap(text.range(of: "the "))].link, nil)
    }
}
