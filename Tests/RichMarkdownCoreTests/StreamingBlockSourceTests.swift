// Author: JunyoungJung
// Date: 2026-12-02

import Testing
@testable import RichMarkdownCore

@Suite struct StreamingBlockSourceTests {
    @Test func lateReferenceResolvesWithoutMovingExistingBlocks() throws {
        let prefix = "[Swift 공식 문서][swift]\n\n~~~swift\nlet value = 1\n~~~"
        let preview = parse(prefix)
        let final = parse(prefix + "\n\n[swift]: https://swift.org")
        #expect(preview.blockSourceRanges == final.blockSourceRanges)
        #expect(final.blocks.count == 2)
        guard case .paragraph(let runs) = try #require(final.blocks.first) else {
            Issue.record("첫 블록은 문단이어야 합니다.")
            return
        }
        #expect(runs.contains {
            if case .link(let label, let url) = $0.content {
                return label == "Swift 공식 문서" && url.absoluteString == "https://swift.org"
            }
            return false
        })
    }

    @Test func fenceStatusIsIndependentForEachDiagram() {
        let prefix = "~~~~mermaid\nflowchart LR\nA --> B\n~~~~\n\n> ```mermaid\n> graph TD\n> X --> Y"
        let preview = parse(prefix)
        let final = parse(prefix + "\n> ```")
        #expect(fences(in: preview.blocks) == [.closed, .open])
        #expect(fences(in: final.blocks) == [.closed, .closed])
        #expect(preview.blockSourceRanges.map { $0?.lowerBound } == final.blockSourceRanges.map { $0?.lowerBound })
    }

    @Test func fencedSourceRangePreservesOriginalCRLFAndTabs() throws {
        let body = "\tlet value = \"**literal**\"  \r\n\r\n"
        let code = "```swift title=example\r\n" + body + "```"
        let source = "한글 👩‍💻\r\n\r\n" + code + "\r\n"
        let document = parse(source)
        let range = try #require(document.blockSourceRanges.last ?? nil)
        #expect(String(decoding: Array(source.utf8)[range], as: UTF8.self) == code)
        #expect(fences(in: document.blocks) == [.closed])
    }

    @Test func indentedMarkerDoesNotCloseTopLevelFence() {
        #expect(fences(in: parse("```swift\n    ```").blocks) == [.open])
        #expect(fences(in: parse("    ```swift\n    let value = 1").blocks) == [.indented])
    }

    @Test func indentedMarkerDoesNotCloseQuotedFence() {
        let source = "> ```swift\n>     ```"
        #expect(fences(in: parse(source).blocks) == [.open])
        #expect(fences(in: parse(source + "\n> ```").blocks) == [.closed])
    }

    private func parse(_ source: String) -> ParsedDocument {
        RichMarkdownParser.parse(markdown: source, dollarMath: [])
    }

    private func fences(in blocks: [ParsedBlock]) -> [ParsedCodeFence] {
        blocks.flatMap { block -> [ParsedCodeFence] in
            return switch block {
            case .codeBlock(_, _, let status): [status]
            case .blockQuote(let children): fences(in: children)
            default: []
            }
        }
    }
}
