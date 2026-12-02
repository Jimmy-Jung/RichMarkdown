import Foundation

/// 원문 UTF-8 byte 배열에서 수식 span을 찾는다. DEVELOPMENT.md §3.
///
/// - 수식은 1차 Markdown AST가 아니라 원문 전체에서 탐색한다.
///   `\(a * b\)`, `\(x_[i]\)`, link-like source처럼 Markdown 기호가 든 LaTeX를
///   노드 분할과 무관하게 보호하기 위함이다.
/// - code/HTML 전체 범위는 hard barrier: 내부 delimiter를 절대 수식으로 보지 않고
///   경계를 가로지르는 매칭도 없다.
/// - link/image 전체 범위는 soft range: 수식 span이 완전히 포함하면 수식이 이기고,
///   delimiter가 range 안에 있으면(부분 겹침 포함) 수식이 아니다.
///   → `[\(x\)](url)`은 보호되고 `\([a](b)\)`는 수식이다.
/// - 먼저 문단 전체를 감싼 표시 수식을 찾고, 남은 범위에서 문단 중간의 표시 수식과 인라인 수식을 찾는다.
package struct MathScanner: Sendable {
    package struct Result: Sendable {
        package var spans: [ProtectedMathSpan]
        package var diagnostics: [MathDiagnostic]
    }

    private let bytes: [UInt8]
    /// 정렬·병합된 hard barrier (code/HTML 전체 범위).
    private let hardRanges: [Range<Int>]
    /// 정렬·병합된 soft range (link/image 전체 범위).
    private let softRanges: [Range<Int>]
    private let paragraphRanges: [Range<Int>]
    private let dollarMath: DollarMathOptions
    /// 줄 종료(LF·CR) byte 위치(오름차순). opener마다 줄 끝까지 훑으면 한 줄에 구분자가 많을 때 O(n²)다
    /// (fixture pathological/mixed-delimiters-50000: 95 KB 한 줄에 span 2만 개).
    private let newlinePositions: [Int]

    package init(
        bytes: [UInt8],
        forbiddenRanges: [Range<Int>],
        softRanges: [Range<Int>] = [],
        paragraphRanges: [Range<Int>],
        dollarMath: DollarMathOptions
    ) {
        self.bytes = bytes
        self.newlinePositions = bytes.indices.filter { bytes[$0] == 0x0A || bytes[$0] == 0x0D }
        self.hardRanges = Self.merged(forbiddenRanges)
        self.softRanges = Self.merged(softRanges)
        self.paragraphRanges = paragraphRanges.sorted { $0.lowerBound < $1.lowerBound }
        self.dollarMath = dollarMath
    }

    package init(
        bytes: [UInt8],
        forbiddenRanges: [Range<Int>],
        softRanges: [Range<Int>] = [],
        paragraphRanges: [Range<Int>],
        parsesDollarMath: Bool
    ) {
        self.init(
            bytes: bytes,
            forbiddenRanges: forbiddenRanges,
            softRanges: softRanges,
            paragraphRanges: paragraphRanges,
            dollarMath: DollarMathOptions(parsesDollarMath: parsesDollarMath)
        )
    }

    package func scan() -> Result {
        var spans: [ProtectedMathSpan] = []
        var diagnostics: [MathDiagnostic] = []

        // 1) block 수식: 공백 제외 paragraph 전체가 \[...\] 또는 opt-in $$...$$
        for paragraph in paragraphRanges {
            guard !intersectsHard(paragraph) else { continue }
            if let span = blockSpan(inParagraph: paragraph, diagnostics: &diagnostics) {
                spans.append(span)
            }
        }

        // 2) 나머지 수식: 코드·HTML과 이미 찾은 블록을 제외한 구간에서 탐색.
        var barriers = hardRanges + spans.map(\.originalUTF8Range)
        barriers = Self.merged(barriers)
        for segment in allowedSegments(excluding: barriers) {
            scanInline(in: segment, spans: &spans, diagnostics: &diagnostics)
        }

        spans.sort { $0.originalUTF8Range.lowerBound < $1.originalUTF8Range.lowerBound }
        // 3) 엔진에 들어갈 latex(구분자 제외)가 4 KiB를 넘으면 진단을 남긴다. span은 그대로 보호해
        //    Markdown이 내부를 해석하지 않게 하고, 렌더 단계가 원문으로 표시한다 (InputLimits §6).
        for span in spans where span.latex.utf8.count > InputLimits.maxMathSourceUTF8Bytes {
            diagnostics.append(MathDiagnostic(kind: .oversizedMathSource, utf8Range: span.originalUTF8Range))
        }
        return Result(spans: spans, diagnostics: diagnostics)
    }

    // MARK: - Block math

    private func blockSpan(
        inParagraph paragraph: Range<Int>,
        diagnostics: inout [MathDiagnostic]
    ) -> ProtectedMathSpan? {
        let trimmed = trimWhitespace(paragraph)
        guard trimmed.count >= 4 else { return nil }
        let s = trimmed.lowerBound
        let e = trimmed.upperBound

        // \[ ... \]
        if bytes[s] == UInt8(ascii: "\\"), bytes[s + 1] == UInt8(ascii: "["), !isBackslashEscaped(at: s) {
            guard let close = firstUnescapedDelimiter(prefixByte: UInt8(ascii: "\\"), byte: UInt8(ascii: "]"),
                                                     in: (s + 2)..<e) else {
                diagnostics.append(MathDiagnostic(kind: .unterminatedDelimiter, utf8Range: trimmed))
                return nil
            }
            // 문단 앞에서 시작해도 닫는 구분자 뒤에 본문이 있으면 아래 스캔에서 처리한다.
            guard close + 2 == e else { return nil }
            let inner = trimWhitespace((s + 2)..<(e - 2))
            guard !inner.isEmpty else {
                diagnostics.append(MathDiagnostic(kind: .emptyMath, utf8Range: trimmed))
                return nil
            }
            guard softRangesAllow(span: trimmed, content: (s + 2)..<(e - 2)) else { return nil }
            return makeSpan(range: trimmed, kind: .displayBracket)
        }

        // $$ ... $$ (opt-in). $$는 $보다 먼저 판정한다.
        if !dollarMath.isEmpty,
           bytes[s] == UInt8(ascii: "$"), bytes[s + 1] == UInt8(ascii: "$"), !isBackslashEscaped(at: s) {
            guard e - s >= 5,
                  bytes[e - 2] == UInt8(ascii: "$"), bytes[e - 1] == UInt8(ascii: "$"),
                  !isBackslashEscaped(at: e - 2)
            else {
                diagnostics.append(MathDiagnostic(kind: .unterminatedDelimiter, utf8Range: trimmed))
                return nil
            }
            if firstDollarDollar(in: (s + 2)..<(e - 2)) != nil {
                diagnostics.append(MathDiagnostic(kind: .nestedDelimiter, utf8Range: trimmed))
                return nil
            }
            let inner = trimWhitespace((s + 2)..<(e - 2))
            guard !inner.isEmpty else {
                diagnostics.append(MathDiagnostic(kind: .emptyMath, utf8Range: trimmed))
                return nil
            }
            guard softRangesAllow(span: trimmed, content: (s + 2)..<(e - 2)) else { return nil }
            return makeSpan(range: trimmed, kind: .displayDollar)
        }

        return nil
    }

    // MARK: - Inline math

    private func scanInline(
        in segment: Range<Int>,
        spans: inout [ProtectedMathSpan],
        diagnostics: inout [MathDiagnostic]
    ) {
        var i = segment.lowerBound
        // 같은 줄에서 한 번 `\)`가 없다고 판정되면 그 줄의 나머지 `\(`도 닫히지 않는다. opener마다 줄 끝까지
        // 다시 훑으면 O(n²)다 (fixture pathological/paren-math-open-run-10000).
        var unterminatedParenLine: Range<Int>?
        var bracketSearchExhaustedUntil = segment.lowerBound
        while i < segment.upperBound {
            let b = bytes[i]
            if b == UInt8(ascii: "\\"), i + 1 < segment.upperBound,
               bytes[i + 1] == UInt8(ascii: "("), !isBackslashEscaped(at: i) {
                if let line = unterminatedParenLine, line.contains(i) {
                    diagnostics.append(MathDiagnostic(kind: .unterminatedDelimiter, utf8Range: i..<line.upperBound))
                    i += 2
                    continue
                }
                let outcome = inlineParenSpan(openingAt: i, segment: segment, diagnostics: &diagnostics)
                if let lineEnd = outcome.unterminatedLineEnd { unterminatedParenLine = i..<lineEnd }
                if let span = outcome.span {
                    spans.append(span)
                    i = span.originalUTF8Range.upperBound
                } else {
                    i = outcome.nextIndex
                }
                continue
            }
            if b == UInt8(ascii: "\\"), i + 1 < segment.upperBound,
               bytes[i + 1] == UInt8(ascii: "["), !isBackslashEscaped(at: i) {
                if i >= bracketSearchExhaustedUntil, !insideSoftRange(i),
                   let paragraph = paragraph(containing: i) {
                    let limit = min(paragraph.upperBound, segment.upperBound)
                    let contentStart = i + 2
                    if contentStart <= limit,
                       let close = firstUnescapedDelimiter(prefixByte: UInt8(ascii: "\\"), byte: UInt8(ascii: "]"),
                                                          in: contentStart..<limit) {
                        let content = contentStart..<close
                        let range = i..<(close + 2)
                        if firstUnescapedDelimiter(prefixByte: UInt8(ascii: "\\"), byte: UInt8(ascii: "["),
                                                   in: content) != nil {
                            diagnostics.append(MathDiagnostic(kind: .nestedDelimiter, utf8Range: range))
                            i = range.upperBound
                            continue
                        }
                        if !trimWhitespace(content).isEmpty, softRangesAllow(span: range, content: content) {
                            spans.append(makeSpan(range: range, kind: .displayBracket))
                            i = range.upperBound
                            continue
                        }
                    } else {
                        bracketSearchExhaustedUntil = limit
                    }
                }
                diagnostics.append(
                    MathDiagnostic(kind: .nonParagraphDisplayDelimiter, utf8Range: i..<min(i + 2, segment.upperBound))
                )
                i += 2
                continue
            }
            if !dollarMath.isEmpty, b == UInt8(ascii: "$"), !isBackslashEscaped(at: i) {
                // $$를 $보다 먼저 판정한다. inline 위치의 $$는 `.inlineDouble`일 때만 수식이다.
                if i + 1 < segment.upperBound, bytes[i + 1] == UInt8(ascii: "$") {
                    if dollarMath.contains(.inlineDouble),
                       let span = inlineDoubleDollarSpan(openingAt: i, segment: segment) {
                        spans.append(span)
                        i = span.originalUTF8Range.upperBound
                        continue
                    }
                    i += 2
                    continue
                }
                if dollarMath.contains(.single),
                   let span = inlineDollarSpan(openingAt: i, segment: segment) {
                    spans.append(span)
                    i = span.originalUTF8Range.upperBound
                    continue
                }
                i += 1
                continue
            }
            i += 1
        }
    }

    private func paragraph(containing offset: Int) -> Range<Int>? {
        var low = 0
        var high = paragraphRanges.count
        while low < high {
            let mid = (low + high) / 2
            if paragraphRanges[mid].upperBound <= offset { low = mid + 1 } else { high = mid }
        }
        guard low < paragraphRanges.count, paragraphRanges[low].contains(offset) else { return nil }
        return paragraphRanges[low]
    }

    /// `\( ... \)` — 한 logical line의 inline 수식.
    ///
    /// 수식이 아닐 때는 다음 스캔 위치도 함께 돌려준다. 중첩·빈 구분자는 닫는
    /// delimiter 뒤로 건너뛰어야 구간 전체가 plain text로 남는다. 미완성 구분자는
    /// 여는 delimiter 뒤부터 계속 탐색해 같은 줄의 다른 후보를 놓치지 않는다.
    private func inlineParenSpan(
        openingAt open: Int,
        segment: Range<Int>,
        diagnostics: inout [MathDiagnostic]
    ) -> (span: ProtectedMathSpan?, nextIndex: Int, unterminatedLineEnd: Int?) {
        // 여는 delimiter가 link/image 내부에 있으면 수식이 아니다.
        guard !insideSoftRange(open) else { return (nil, open + 2, nil) }
        let contentStart = open + 2
        let lineEnd = endOfLine(from: contentStart, limit: segment.upperBound)
        guard let close = firstUnescapedDelimiter(prefixByte: UInt8(ascii: "\\"), byte: UInt8(ascii: ")"),
                                                  in: contentStart..<lineEnd)
        else {
            diagnostics.append(MathDiagnostic(kind: .unterminatedDelimiter, utf8Range: open..<lineEnd))
            return (nil, open + 2, lineEnd)
        }
        let end = close + 2
        // 중첩 opener는 구간 전체가 plain text + diagnostic이다.
        if firstUnescapedDelimiter(prefixByte: UInt8(ascii: "\\"), byte: UInt8(ascii: "("),
                                   in: contentStart..<close) != nil {
            diagnostics.append(MathDiagnostic(kind: .nestedDelimiter, utf8Range: open..<end))
            return (nil, end, nil)
        }
        let inner = trimWhitespace(contentStart..<close)
        guard !inner.isEmpty else {
            diagnostics.append(MathDiagnostic(kind: .emptyMath, utf8Range: open..<end))
            return (nil, end, nil)
        }
        guard softRangesAllow(span: open..<end, content: contentStart..<close) else {
            return (nil, end, nil)
        }
        return (makeSpan(range: open..<end, kind: .inlineParen), end, nil)
    }

    /// `$ ... $` — v1 자체 규칙 (DEVELOPMENT.md §3):
    /// 여는 `$` 바로 뒤/닫는 `$` 바로 앞 공백 금지, 닫는 `$` 뒤 숫자 금지, 줄바꿈 금지.
    private func inlineDollarSpan(openingAt open: Int, segment: Range<Int>) -> ProtectedMathSpan? {
        guard !insideSoftRange(open) else { return nil }
        let contentStart = open + 1
        let lineEnd = endOfLine(from: contentStart, limit: segment.upperBound)
        guard contentStart < lineEnd, !isSpaceOrTab(bytes[contentStart]) else { return nil }

        var candidate = contentStart
        while let close = firstUnescapedDelimiter(prefixByte: nil, byte: UInt8(ascii: "$"),
                                                  in: candidate..<lineEnd) {
            // 닫는 후보가 $$의 일부이면 무효.
            if close + 1 < lineEnd, bytes[close + 1] == UInt8(ascii: "$") {
                candidate = close + 2
                continue
            }
            let validBefore = close > contentStart && !isSpaceOrTab(bytes[close - 1])
            let validAfter = close + 1 >= lineEnd || !isASCIIDigit(bytes[close + 1])
            if validBefore && validAfter {
                guard softRangesAllow(span: open..<(close + 1), content: contentStart..<close) else {
                    candidate = close + 1
                    continue
                }
                return makeSpan(range: open..<(close + 1), kind: .inlineDollar)
            }
            candidate = close + 1
        }
        return nil
    }

    /// `$$ ... $$` — 문장 안 inline 수식(opt-in `.inlineDouble`). `$...$`와 같은 공백·숫자·줄바꿈 규칙.
    /// paragraph 전체를 감싼 `$$`는 block 단계에서 먼저 잡히므로 여기 오지 않는다.
    private func inlineDoubleDollarSpan(openingAt open: Int, segment: Range<Int>) -> ProtectedMathSpan? {
        guard !insideSoftRange(open) else { return nil }
        let contentStart = open + 2
        let lineEnd = endOfLine(from: contentStart, limit: segment.upperBound)
        guard contentStart < lineEnd, !isSpaceOrTab(bytes[contentStart]) else { return nil }

        var candidate = contentStart
        while let close = firstDollarDollar(in: candidate..<lineEnd) {
            let end = close + 2
            let validBefore = close > contentStart && !isSpaceOrTab(bytes[close - 1])
            let validAfter = end >= lineEnd || !isASCIIDigit(bytes[end])
            if validBefore && validAfter {
                guard softRangesAllow(span: open..<end, content: contentStart..<close) else {
                    candidate = end
                    continue
                }
                return makeSpan(range: open..<end, kind: .inlineDoubleDollar)
            }
            candidate = close + 1
        }
        return nil
    }

    // MARK: - Soft range 규칙

    /// span과 겹치는 모든 soft range(link/image)가 content 안에 완전히 포함될 때만 수식이 성립한다.
    private func softRangesAllow(span: Range<Int>, content: Range<Int>) -> Bool {
        for soft in softRanges where soft.overlaps(span) {
            guard soft.lowerBound >= content.lowerBound, soft.upperBound <= content.upperBound else {
                return false
            }
        }
        return true
    }

    private func insideSoftRange(_ index: Int) -> Bool {
        softRanges.contains { $0.contains(index) }
    }

    // MARK: - Byte helpers

    private func makeSpan(range: Range<Int>, kind: MathKind) -> ProtectedMathSpan {
        let source = String(decoding: bytes[range], as: UTF8.self)
        return ProtectedMathSpan(originalUTF8Range: range, kind: kind, source: source)
    }

    /// index 위치 byte 바로 앞의 연속 backslash 수가 홀수면 escape된 것이다.
    private func isBackslashEscaped(at index: Int) -> Bool {
        var count = 0
        var i = index - 1
        while i >= 0, bytes[i] == UInt8(ascii: "\\") {
            count += 1
            i -= 1
        }
        return count % 2 == 1
    }

    /// `prefixByte`가 nil이면 단일 byte delimiter, 있으면 2-byte delimiter(prefix+byte)를 찾는다.
    /// escape된 delimiter는 건너뛴다. 반환값은 delimiter 시작 index.
    private func firstUnescapedDelimiter(prefixByte: UInt8?, byte: UInt8, in range: Range<Int>) -> Int? {
        var i = range.lowerBound
        while i < range.upperBound {
            if let prefix = prefixByte {
                if bytes[i] == prefix, i + 1 < range.upperBound, bytes[i + 1] == byte,
                   !isBackslashEscaped(at: i) {
                    return i
                }
            } else if bytes[i] == byte, !isBackslashEscaped(at: i) {
                return i
            }
            i += 1
        }
        return nil
    }

    private func firstDollarDollar(in range: Range<Int>) -> Int? {
        var i = range.lowerBound
        while i + 1 < range.upperBound {
            if bytes[i] == UInt8(ascii: "$"), bytes[i + 1] == UInt8(ascii: "$"),
               !isBackslashEscaped(at: i) {
                return i
            }
            i += 1
        }
        return nil
    }

    private func endOfLine(from start: Int, limit: Int) -> Int {
        // newlinePositions에서 start 이상인 첫 위치를 이진 탐색한다.
        var low = 0
        var high = newlinePositions.count
        while low < high {
            let mid = (low + high) / 2
            if newlinePositions[mid] < start { low = mid + 1 } else { high = mid }
        }
        return low < newlinePositions.count ? min(newlinePositions[low], limit) : limit
    }

    private func trimWhitespace(_ range: Range<Int>) -> Range<Int> {
        var s = range.lowerBound
        var e = range.upperBound
        while s < e, isWhitespaceByte(bytes[s]) { s += 1 }
        while e > s, isWhitespaceByte(bytes[e - 1]) { e -= 1 }
        return s..<e
    }

    private func isWhitespaceByte(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
    }

    private func isSpaceOrTab(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 }
    private func isASCIIDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }

    private func intersectsHard(_ range: Range<Int>) -> Bool {
        hardRanges.contains { $0.overlaps(range) }
    }

    private func allowedSegments(excluding barriers: [Range<Int>]) -> [Range<Int>] {
        var segments: [Range<Int>] = []
        var cursor = 0
        for barrier in barriers {
            if cursor < barrier.lowerBound {
                segments.append(cursor..<barrier.lowerBound)
            }
            cursor = max(cursor, barrier.upperBound)
        }
        if cursor < bytes.count {
            segments.append(cursor..<bytes.count)
        }
        return segments
    }

    private static func merged(_ ranges: [Range<Int>]) -> [Range<Int>] {
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int>] = []
        for range in sorted {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
