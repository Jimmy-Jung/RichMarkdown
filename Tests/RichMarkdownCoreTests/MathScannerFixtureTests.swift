import Testing
@testable import RichMarkdownCore

/// DEVELOPMENT.md §8 parser/보안 fixture.
/// "구현한 규칙과 fixture가 실제 계약이다."
@Suite struct MathScannerFixtureTests {

    // MARK: - Helpers

    private func parse(_ markdown: String, dollar: Bool = false) -> ParsedDocument {
        RichMarkdownParser.parse(markdown: markdown, parsesDollarMath: dollar)
    }

    private func parse(_ markdown: String, dollarMath: DollarMathOptions) -> ParsedDocument {
        RichMarkdownParser.parse(markdown: markdown, dollarMath: dollarMath)
    }

    private func firstParagraphRuns(_ document: ParsedDocument) -> [InlineRun] {
        for block in document.blocks {
            if case .paragraph(let runs) = block { return runs }
        }
        return []
    }

    private func plainText(of runs: [InlineRun]) -> String {
        runs.map { run in
            switch run.content {
            case .text(let s): return s
            case .code(let s): return s
            case .math(let seg): return seg.source
            case .link(let t, _): return t
            case .hardBreak: return "\n"
            case .softBreak: return " "
            }
        }.joined()
    }

    // MARK: - 기본 delimiter

    @Test func inlineParenMath() {
        let doc = parse(#"원의 넓이는 \( A = \pi r^2 \)입니다."#)
        let segments = doc.allMathSegments
        #expect(segments.count == 1)
        #expect(segments.first?.kind == .inlineParen)
        #expect(segments.first?.source == #"\( A = \pi r^2 \)"#)
        #expect(segments.first?.latex == #"A = \pi r^2"#)
        #expect(plainText(of: firstParagraphRuns(doc)) == #"원의 넓이는 \( A = \pi r^2 \)입니다."#)
    }

    @Test func displayBracketWholeParagraphIsBlockMath() {
        let doc = parse("본문\n\n\\[ E = mc^2 \\]\n\n다음")
        #expect(doc.blocks.contains { block in
            if case .blockMath(let seg) = block {
                return seg.kind == .displayBracket && seg.latex == "E = mc^2"
            }
            return false
        })
    }

    @Test func displayBracketsSplitParagraphPreservingStyleAndSource() throws {
        let text = #"**공비는** \[r=3\] &amp; 다음은 \[s=9\] 입니다."#
        let doc = parse(text)
        try #require(doc.blocks.count == 5)
        #expect(doc.allMathSegments.map(\.kind) == [.displayBracket, .displayBracket])
        #expect(doc.allMathSegments.map(\.latex) == ["r=3", "s=9"])
        #expect(doc.diagnostics.isEmpty)
        #expect(doc.blocks[0] == .paragraph([InlineRun(content: .text("공비는"), bold: true)]))
        #expect(doc.blocks[2] == .paragraph([InlineRun(content: .text("& 다음은"))]))
        #expect(doc.blocks[4] == .paragraph([InlineRun(content: .text("입니다."))]))
        let bytes = Array(text.utf8)
        #expect(doc.blockSourceRanges.compactMap { $0 }.map { String(decoding: bytes[$0], as: UTF8.self) }
                == [#"**공비는**"#, #"\[r=3\]"#, "&amp; 다음은", #"\[s=9\]"#, "입니다."])
    }

    @Test func multilineDisplayBracketKeepsSurroundingText() throws {
        let text = "공비는 \\[\nr = 3\n\\] &amp; 다음입니다."
        let doc = parse(text)
        try #require(doc.blocks.count == 3)
        #expect(doc.allMathSegments.map(\.latex) == ["r = 3"])
        #expect(doc.blocks[0] == .paragraph([InlineRun(content: .text("공비는"))]))
        #expect(doc.blocks[2] == .paragraph([InlineRun(content: .text("& 다음입니다."))]))
        #expect(doc.diagnostics.isEmpty)
    }

    @Test func displayBracketDoesNotCrossParagraphOrCode() {
        #expect(parse("앞 \\[x\n\n다음\\] 끝").allMathSegments.isEmpty)
        #expect(parse(#"앞 \[x `code` y\] 끝"#).allMathSegments.isEmpty)
        #expect(parse(#"앞 \\[x\\] 끝"#).allMathSegments.isEmpty)
    }

    // MARK: - inline $$ ... $$ (opt-in .inlineDouble)

    @Test func inlineDoubleDollarStaysPlainWithoutOptIn() {
        let doc = parse("총합($$f(1)$$) 및 상수항($$f(0)$$)", dollarMath: [.single])
        #expect(doc.allMathSegments.isEmpty)
        #expect(plainText(of: firstParagraphRuns(doc)) == "총합($$f(1)$$) 및 상수항($$f(0)$$)")
    }

    @Test func inlineDoubleDollarParsesMidParagraphWhenOptedIn() {
        let doc = parse("총합($$f(1)$$) 및 상수항($$f(0)$$)을 구한다.", dollarMath: [.single, .inlineDouble])
        let segments = doc.allMathSegments
        #expect(segments.map(\.kind) == [.inlineDoubleDollar, .inlineDoubleDollar])
        #expect(segments.map(\.latex) == ["f(1)", "f(0)"])
        #expect(segments.allSatisfy { !$0.kind.isDisplay })
        #expect(plainText(of: firstParagraphRuns(doc)) == "총합($$f(1)$$) 및 상수항($$f(0)$$)을 구한다.")
    }

    @Test func inlineDoubleDollarWorksWithoutSingleDollar() {
        let doc = parse("가격은 $5, 식은 $$x^2$$", dollarMath: [.inlineDouble])
        #expect(doc.allMathSegments.map(\.latex) == ["x^2"])
    }

    @Test func inlineDoubleDollarFollowsSpacingDigitAndLineRules() {
        let options: DollarMathOptions = [.single, .inlineDouble]
        #expect(parse("$$5 and $$6", dollarMath: options).allMathSegments.isEmpty)
        #expect(parse("값 $$ x $$ 값", dollarMath: options).allMathSegments.isEmpty)
        #expect(parse("값 $$x$$5", dollarMath: options).allMathSegments.isEmpty)
        #expect(parse("열림 $$a\nb$$ 닫힘", dollarMath: options).allMathSegments.isEmpty)
        #expect(parse(#"이스케이프 \$$x$$"#, dollarMath: options).allMathSegments.isEmpty)
    }

    @Test func paragraphWideDoubleDollarStaysDisplayWithInlineDoubleEnabled() {
        let doc = parse("본문\n\n$$ E = mc^2 $$\n\n다음", dollarMath: [.single, .inlineDouble])
        #expect(doc.blocks.contains { block in
            if case .blockMath(let seg) = block {
                return seg.kind == .displayDollar && seg.latex == "E = mc^2"
            }
            return false
        })
        #expect(doc.allMathSegments.count == 1)
    }

    @Test func inlineDoubleDollarRespectsCodeBarrierAndSingleDollarCoexists() {
        let options: DollarMathOptions = [.single, .inlineDouble]
        #expect(parse("코드 `$$x$$` 안", dollarMath: options).allMathSegments.isEmpty)
        let mixed = parse("단일 $a$ 와 이중 $$b$$", dollarMath: options)
        #expect(mixed.allMathSegments.map(\.kind) == [.inlineDollar, .inlineDoubleDollar])
        #expect(mixed.allMathSegments.map(\.latex) == ["a", "b"])
    }

    // MARK: - escape (연속 backslash 홀짝)

    @Test func escapedBackslashBeforeParenIsNotDelimiter() {
        let doc = parse(#"\\(x\\)"#)
        #expect(doc.allMathSegments.isEmpty)
    }

    @Test func tripleBackslashParenIsDelimiter() {
        let doc = parse(#"\\\(x\)"#)
        #expect(doc.allMathSegments.map(\.latex) == ["x"])
    }

    // MARK: - 빈/미완성/중첩 delimiter

    @Test func unterminatedInlineMathStaysPlain() {
        let doc = parse(#"열림만 \(x + y 끝"#)
        #expect(doc.allMathSegments.isEmpty)
        #expect(doc.diagnostics.contains { $0.kind == .unterminatedDelimiter })
    }

    @Test func emptyInlineMathStaysPlain() {
        let doc = parse(#"빈 수식 \(\) 이다"#)
        #expect(doc.allMathSegments.isEmpty)
        #expect(doc.diagnostics.contains { $0.kind == .emptyMath })
    }

    @Test func nestedDelimiterStaysPlainTextEntirely() {
        let doc = parse(#"중첩 \(a \(b\) c\) 다"#)
        #expect(doc.diagnostics.contains { $0.kind == .nestedDelimiter })
        // 안쪽 \(b\)도 수식으로 승격되지 않는다: 중첩 구간 전체가 plain text다.
        #expect(doc.allMathSegments.isEmpty)
        #expect(plainText(of: firstParagraphRuns(doc)).contains("c"))
    }

    @Test func openerBeforeCloseIsNestedNotUnterminated() {
        // 닫는 delimiter 앞에 opener가 또 있으면 중첩으로 판정해 구간 전체가 plain text다.
        let doc = parse(#"미완성 \(a 그리고 \(x+y\) 끝"#)
        #expect(doc.allMathSegments.isEmpty)
        #expect(doc.diagnostics.contains { $0.kind == .nestedDelimiter })
    }

    @Test func unterminatedOpenerDoesNotHideMathOnNextLine() {
        // \(...\)는 한 logical line 안에서만 닫힌다. 다음 줄의 수식은 정상 인식한다.
        let doc = parse("미완성 \\(a 끝\n정상 \\(x+y\\) 끝")
        #expect(doc.allMathSegments.map(\.latex) == ["x+y"])
        #expect(doc.diagnostics.contains { $0.kind == .unterminatedDelimiter })
    }

    @Test func emptyMathDoesNotSwallowFollowingMath() {
        let doc = parse(#"빈 \(\) 뒤 \(z\)"#)
        #expect(doc.allMathSegments.map(\.latex) == ["z"])
        #expect(doc.diagnostics.contains { $0.kind == .emptyMath })
    }

    // MARK: - Dollar math (opt-in)

    @Test func dollarMathDisabledByDefault() {
        #expect(parse(#"가격 $a+b$ 이다"#).allMathSegments.isEmpty)
    }

    @Test func dollarInlineMathWhenEnabled() {
        let segments = parse(#"수식 $a+b$ 이다"#, dollar: true).allMathSegments
        #expect(segments.count == 1)
        #expect(segments.first?.kind == .inlineDollar)
        #expect(segments.first?.latex == "a+b")
    }

    @Test func currencyFiveDollarsStaysPlain() {
        #expect(parse("$5", dollar: true).allMathSegments.isEmpty)
    }

    @Test func currencyRangeStaysPlain() {
        #expect(parse("$5 and $10", dollar: true).allMathSegments.isEmpty)
    }

    @Test func closingDollarFollowedByDigitStaysPlain() {
        #expect(parse("$x$5", dollar: true).allMathSegments.isEmpty)
    }

    @Test func escapedDollarIsNotDelimiter() {
        #expect(parse(#"\$x\$"#, dollar: true).allMathSegments.isEmpty)
    }

    @Test func adjacentDollarDollarInlineStaysPlain() {
        #expect(parse("a $$b$$ c", dollar: true).allMathSegments.isEmpty)
    }

    @Test func wholeParagraphDollarDollarIsBlockMath() {
        let segments = parse("$$ x^2 $$", dollar: true).allMathSegments
        #expect(segments.count == 1)
        #expect(segments.first?.kind == .displayDollar)
        #expect(segments.first?.latex == "x^2")
    }

    @Test func openingDollarFollowedBySpaceStaysPlain() {
        #expect(parse("$ x$", dollar: true).allMathSegments.isEmpty)
    }

    @Test func closingDollarPrecededBySpaceStaysPlain() {
        #expect(parse("$x $", dollar: true).allMathSegments.isEmpty)
    }

    @Test func inlineDollarDoesNotCrossNewline() {
        #expect(parse("$a\nb$", dollar: true).allMathSegments.isEmpty)
    }

    // MARK: - Markdown 기호가 든 수식

    @Test func mathWithAsteriskSurvivesMarkdown() {
        let doc = parse(#"곱 \(a * b\) 과 \(c * d\)"#)
        #expect(doc.allMathSegments.map(\.latex) == ["a * b", "c * d"])
        #expect(!firstParagraphRuns(doc).contains { $0.italic || $0.bold })
    }

    @Test func mathWithUnderscoreBracketSurvivesMarkdown() {
        #expect(parse(#"첨자 \(x_[i]\) 이다"#).allMathSegments.map(\.latex) == ["x_[i]"])
    }

    @Test func linkLikeMathSourceSurvives() {
        #expect(parse(#"수식 \([a](b)\) 이다"#).allMathSegments.map(\.latex) == ["[a](b)"])
    }

    // MARK: - 금지 문맥 (code/HTML/link/image)

    @Test func inlineCodeProtectsDelimiters() {
        let doc = parse(#"코드 `\(x\)` 는 수식이 아니다"#)
        #expect(doc.allMathSegments.isEmpty)
        #expect(firstParagraphRuns(doc).contains {
            if case .code(#"\(x\)"#) = $0.content { return true } else { return false }
        })
    }

    @Test func fencedCodeBlockProtectsDelimiters() {
        let doc = parse("```\n\\(x\\)\n```")
        #expect(doc.allMathSegments.isEmpty)
        #expect(doc.blocks.contains {
            if case .codeBlock(_, #"\(x\)"#, _) = $0 { return true } else { return false }
        })
    }

    @Test func tildeFenceProtectsDelimiters() {
        #expect(parse("~~~\n\\(x\\)\n~~~").allMathSegments.isEmpty)
    }

    @Test func longBacktickFenceProtectsDelimiters() {
        #expect(parse("`````\n\\(x\\)\n`````").allMathSegments.isEmpty)
    }

    @Test func indentedCodeProtectsDelimiters() {
        #expect(parse("본문\n\n    \\(x\\)\n").allMathSegments.isEmpty)
    }

    @Test func htmlBlockProtectsDelimitersAndShowsLiteral() {
        let doc = parse("<div>\n\\(x\\)\n</div>")
        #expect(doc.allMathSegments.isEmpty)
        #expect(doc.blocks.contains { block in
            if case .paragraph(let runs) = block {
                return plainText(of: runs).contains("<div>")
            }
            return false
        })
    }

    @Test func linkInternalDelimiterProtected() {
        #expect(parse(#"[\(x\)](https://example.com)"#).allMathSegments.isEmpty)
    }

    @Test func imageAltOnlyAndInternalDelimiterProtected() {
        let doc = parse(#"![대체 \(x\) 텍스트](https://example.com/i.png)"#)
        #expect(doc.allMathSegments.isEmpty)
        let text = plainText(of: firstParagraphRuns(doc))
        #expect(text.contains("대체"))
        #expect(!text.contains("example.com"))
    }

    // MARK: - 링크 allowlist

    @Test(arguments: ["https://a.com", "http://a.com", "mailto:a@b.com"])
    func allowedSchemesBecomeLinks(destination: String) {
        let runs = firstParagraphRuns(parse("[라벨](\(destination))"))
        #expect(runs.contains {
            if case .link("라벨", _) = $0.content { return true } else { return false }
        })
    }

    @Test(arguments: ["ftp://a.com", "javascript:alert(1)", "/relative/path", "tel:12345"])
    func disallowedSchemeAndRelativeURLStayPlainText(destination: String) {
        let runs = firstParagraphRuns(parse("[라벨](\(destination))"))
        #expect(!runs.contains {
            if case .link = $0.content { return true } else { return false }
        })
        #expect(plainText(of: runs).contains("라벨"))
    }

    /// iOS 16 `URL(string:)`은 규격에 맞지 않는 글자가 있으면 nil이고 iOS 17 이상은 구성 요소 단위로 인코딩한다.
    /// 대체 인코딩이 최신 파서와 같은 문자열을 만들어야 iOS 16에서도 같은 링크가 된다. 기대값은 macOS 26 Foundation
    /// `URL(string:)` 실측(2026-10-14). 호스트·포트는 인코딩하지 않아 깨진 호스트는 계속 링크가 아니다.
    @Test(arguments: [
        ("https://exam#ple.co/exam#ple.com", "https://exam#ple.co/exam%23ple.com"),
        ("https://a.com/b c", "https://a.com/b%20c"),
        ("https://a.com/[x]?q=[1]#f[2]", "https://a.com/%5Bx%5D?q=%5B1%5D#f%5B2%5D"),
        ("https://a.com/%zz%41", "https://a.com/%25zz%2541"),
        ("https://a.com/%41 b", "https://a.com/%2541%20b"),
        ("https://a.com/%41#x#y", "https://a.com/%41#x%23y"),
        ("https://a.com/a\"b<c>d\\e^f`g{h|i}j", "https://a.com/a%22b%3Cc%3Ed%5Ce%5Ef%60g%7Bh%7Ci%7Dj"),
        ("https://a.com/한글?q=값#조각", "https://a.com/%ED%95%9C%EA%B8%80?q=%EA%B0%92#%EC%A1%B0%EA%B0%81"),
        ("https://u[1]@a.com/p", "https://u%5B1%5D@a.com/p"),
        ("https://a.com?x=%e2%82%ac&y=ü", "https://a.com?x=%25e2%2582%25ac&y=%C3%BC"),
        ("mailto:a@b.com?subject=hi there", "mailto:a@b.com?subject=hi%20there"),
        ("https://[::1]:8080/p", "https://[::1]:8080/p"),
        ("https://a.com/'()*!$&+,;=:@~", "https://a.com/'()*!$&+,;=:@~"),
    ])
    func legacyFallbackEncodingMatchesModernURLParser(input: String, expected: String) {
        #expect(LinkPolicy.percentEncodingInvalidCharacters(input) == expected)
        #expect(LinkPolicy.allowedURL(from: input)?.absoluteString == expected)
    }

    @Test(arguments: ["https://ex ample.com/", "http://a.com:80[/p"])
    func invalidHostOrPortStaysPlainText(destination: String) {
        #expect(LinkPolicy.allowedURL(from: destination) == nil)
    }

    // MARK: - Markdown escape 해제

    @Test func escapedPunctuationLosesBackslashInDisplayText() {
        // 2차 파싱 Text 노드를 원문 slice로 되돌리므로 escape 해제를 직접 해야 한다.
        let doc = parse(#"이스케이프한 \$100 과 \*강조 아님\* 과 \_밑줄\_"#)
        #expect(plainText(of: firstParagraphRuns(doc)) == "이스케이프한 $100 과 *강조 아님* 과 _밑줄_")
    }

    @Test func htmlEntitiesUseMarkdownDecodedText() {
        let doc = parse("A &amp; B &#169; &NotEqualTilde; &NotAnEntity;")
        #expect(plainText(of: firstParagraphRuns(doc)) == "A & B © ≂\u{0338} &NotAnEntity;")
    }

    @Test func htmlEntitiesAroundInlineMathRemainDecoded() {
        let doc = parse(#"A &amp; \(x\) &copy;"#)
        #expect(plainText(of: firstParagraphRuns(doc)) == #"A & \(x\) ©"#)
    }

    @Test func decodedEntityCannotCollideWithOpaqueMathMarker() {
        let doc = parse(#"&#xE000;richmarkdown-0&#xE001; &amp; \(x\)"#)
        #expect(
            plainText(of: firstParagraphRuns(doc))
                == "\u{E000}richmarkdown-0\u{E001} & \\(x\\)"
        )
        #expect(doc.allMathSegments.map(\.latex) == ["x"])
    }

    @Test func escapedMathDelimitersKeepBackslash() {
        // 수식으로 인식되지 않은 구분자는 backslash를 유지해야 한다.
        // 그래야 왜 수식이 되지 않았는지 사용자가 볼 수 있다(fail-open 계약).
        let doc = parse(#"미완성 \(x + y 와 빈 \(\) 와 미완성 표시 수식 \[x+y"#)
        let text = plainText(of: firstParagraphRuns(doc))
        #expect(text.contains(#"\(x + y"#))
        #expect(text.contains(#"\(\)"#))
        #expect(text.contains(#"\[x+y"#))
    }

    @Test func escapedBackslashCollapsesToSingle() {
        let doc = parse(#"경로 C:\\temp 와 \\(x\\)"#)
        let text = plainText(of: firstParagraphRuns(doc))
        #expect(text.contains(#"C:\temp"#))
        #expect(text.contains(#"\(x\)"#))
        #expect(doc.allMathSegments.isEmpty)
    }

    @Test func mathSourceKeepsItsBackslashes() {
        // 수식 span은 원래 구분자와 LaTeX backslash를 보존한다.
        let doc = parse(#"수식 \(\frac{a}{b}\) 끝"#)
        #expect(doc.allMathSegments.map(\.source) == [#"\(\frac{a}{b}\)"#])
        #expect(doc.allMathSegments.map(\.latex) == [#"\frac{a}{b}"#])
    }

    @Test func codeSpanKeepsBackslashesLiterally() {
        let doc = parse(#"코드 `\$100` 와 `\(x\)`"#)
        let codes = firstParagraphRuns(doc).compactMap { run -> String? in
            if case .code(let c) = run.content { return c }
            return nil
        }
        #expect(codes == [#"\$100"#, #"\(x\)"#])
    }

    // MARK: - 인라인 강조

    @Test func emphasisFlagsAreCarriedOnRuns() {
        let doc = parse("**bold** 와 *italic* 와 ~~strike~~")
        let runs = firstParagraphRuns(doc)
        #expect(runs.contains { $0.bold && !$0.italic && !$0.strikethrough })
        #expect(runs.contains { $0.italic && !$0.bold })
        #expect(runs.contains { $0.strikethrough })
    }

    // MARK: - 다국어 UTF-8

    @Test func koreanEmojiCombiningRTLOffsets() {
        let markdown = "한글🙂 e\u{301} עברית \\(x+y\\) 뒤"
        let doc = parse(markdown)
        #expect(doc.allMathSegments.map(\.latex) == ["x+y"])
        #expect(plainText(of: firstParagraphRuns(doc)) == markdown)
    }

    // MARK: - 입력 제한

    @Test func oversizedInputIsTruncatedWithMarker() {
        let big = String(repeating: "한", count: 120_000) // 360,000 bytes > 256 KiB
        let doc = parse(big)
        #expect(doc.wasTruncated)
        let all = doc.blocks.compactMap { block -> String? in
            if case .paragraph(let runs) = block { return plainText(of: runs) }
            return nil
        }.joined()
        #expect(all.contains(InputLimits.truncationMarker))
    }

    @Test func deepMarkdownDoesNotCrash() {
        let deep = String(repeating: "> ", count: InputLimits.maxBlockQuoteDepth) + "깊다"
        let doc = parse(deep)
        #expect(!doc.wasTruncated)
        #expect(!doc.blocks.isEmpty)
    }

    @Test func excessiveBlockQuoteDepthIsTruncatedBeforeParsing() {
        let deep = String(repeating: "> ", count: InputLimits.maxBlockQuoteDepth + 1) + "깊다"
        let bounded = InputLimits.bound(deep)
        #expect(bounded.wasTruncated)
        #expect(bounded.text.contains(InputLimits.truncationMarker))

        let doc = parse(deep)
        #expect(doc.wasTruncated)
        #expect(plainText(of: firstParagraphRuns(doc)).contains(InputLimits.truncationMarker))
    }

    @Test func quoteLikeTextInsideFencedCodeDoesNotTriggerDepthLimit() {
        let quoteLikeCode = String(repeating: "> ", count: InputLimits.maxBlockQuoteDepth + 1) + "코드"
        let markdown = "```text\n\(quoteLikeCode)\n```"

        let bounded = InputLimits.bound(markdown)
        #expect(!bounded.wasTruncated)

        let doc = parse(markdown)
        #expect(!doc.wasTruncated)
        #expect(doc.blocks.contains { block in
            if case .codeBlock(_, let code, _) = block {
                return code == quoteLikeCode
            }
            return false
        })
    }

    @Test func deepBlockQuoteAfterCRLineEndingIsTruncated() {
        let deep = String(repeating: "> ", count: InputLimits.maxBlockQuoteDepth + 1) + "깊다"
        let bounded = InputLimits.bound("첫 줄\r\(deep)")
        #expect(bounded.wasTruncated)
    }

    @Test func crlfFenceClosingDoesNotBypassFollowingDepthLimit() {
        let deep = String(repeating: "> ", count: InputLimits.maxBlockQuoteDepth + 1) + "깊다"
        let markdown = "```\r\ncode\r\n```\r\n\(deep)"
        #expect(InputLimits.bound(markdown).wasTruncated)
    }

    @Test func exitingQuotedFenceRestoresDepthLimit() {
        let deep = String(repeating: "> ", count: InputLimits.maxBlockQuoteDepth + 1) + "깊다"
        let markdown = "> ```\noutside\n\(deep)"
        #expect(InputLimits.bound(markdown).wasTruncated)
    }

    @Test func manyNodesDoesNotCrash() {
        let many = Array(repeating: "- 항목 \\(x\\)", count: 500).joined(separator: "\n")
        #expect(!parse(many).blocks.isEmpty)
    }

    @Test(arguments: ["\n", "\r", "\r\n"])
    func commonMarkLineEndingsPreserveMathAndCodeBarriers(lineEnding: String) {
        let source = "앞🙂\(lineEnding)\(lineEnding)"
            + "```text\(lineEnding)\\(code\\)\(lineEnding)```\(lineEnding)\(lineEnding)"
            + #"끝 \(x_[i]\) 뒤"#
        let document = parse(source)

        #expect(document.allMathSegments.map(\.source) == [#"\(x_[i]\)"#])
        #expect(document.allMathSegments.map(\.latex) == ["x_[i]"])
        #expect(plainText(of: firstParagraphRuns(document)) == "앞🙂")
        #expect(document.blocks.contains {
            if case .codeBlock(_, let code, _) = $0 { return code == #"\(code\)"# }
            return false
        })
    }

    @Test(arguments: ["\n", "\r", "\r\n"])
    func inlineScannerRejectsExcessiveQuoteDepthWithoutChangingSource(lineEnding: String) {
        let accepted = String(repeating: "> ", count: InputLimits.maxBlockQuoteDepth)
        let excessive = accepted + "> "
        let math = #"\(x\)"#
        let source = "앞🙂\(lineEnding)\(excessive)\(math)"

        #expect(RichMarkdownParser.scanInlineMathSpans(
            markdown: source,
            parsesDollarMath: false
        ).isEmpty)
        let allowed = accepted + math
        let spans = RichMarkdownParser.scanInlineMathSpans(
            markdown: allowed,
            parsesDollarMath: false
        )
        #expect(spans.map(\.source) == [math])
        #expect(spans.first?.originalUTF8Range == accepted.utf8.count..<allowed.utf8.count)
    }

    @Test func inlineScannerAllowsQuoteLikeFencedCodeAndKeepsOriginalOffsets() {
        let deep = String(repeating: "> ", count: InputLimits.maxBlockQuoteDepth + 1)
        let prefix = "```text\r\n\(deep)\\(code\\)\r\n```\r\n\r\n앞🙂 "
        let math = #"\(x\)"#
        let source = prefix + math
        let spans = RichMarkdownParser.scanInlineMathSpans(
            markdown: source,
            parsesDollarMath: false
        )

        #expect(spans.map(\.source) == [math])
        #expect(spans.first?.originalUTF8Range == prefix.utf8.count..<source.utf8.count)
    }

    @Test func canonicalEditorParagraphEscapesAndVariableCodeFenceStayLiteral() {
        let literals = ["\\# 제목", "\\- 목록", "1\\. 번호", "\\> 인용"]
        let code = "앞\n```\n````\n뒤"
        let markdown = literals.joined(separator: "\n\n")
            + "\n\n`````swift\n\(code)\n`````\n\n마지막"
        let blocks = parse(markdown).blocks
        let text = blocks.compactMap { block -> String? in
            if case .paragraph(let runs) = block { return plainText(of: runs) }
            return nil
        }

        #expect(text == ["# 제목", "- 목록", "1. 번호", "> 인용", "마지막"])
        #expect(blocks.count == 6)
        #expect(blocks.contains {
            if case .codeBlock(let language, let body, _) = $0 { return language == "swift" && body == code }
            return false
        })
    }
}
