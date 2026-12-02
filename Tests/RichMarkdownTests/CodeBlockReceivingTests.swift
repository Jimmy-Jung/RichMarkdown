// Author: JunyoungJung
// Date: 2026-12-02

import SwiftUI
import Testing
import UIKit
@testable import RichMarkdown

/// 수신 중인 코드 블록(펜스가 열려 있고 스트리밍 tail이 그 블록에 닿음)의 표시 규칙.
///
/// 수신 중에는 다이어그램 렌더러와 하이라이터를 쓰지 않고 plain 본문을 그린다. 펜스가 닫히거나 스트림이
/// 끝나면 다이어그램·하이라이트로 바뀐다. 정적 문서의 닫히지 않은 펜스는 수신 중이 아니다.
/// 두 렌더러가 같은 규칙을 따르는지 각각 확인한다.

// MARK: - 가짜 확장

/// 하이라이트를 요청받은 언어를 순서대로 기록한다. 색은 주지 않는다.
@MainActor
private final class RecordingHighlighter: RichMarkdownSyntaxHighlighting {
    private(set) var languages: [String] = []

    nonisolated func spans(for code: String, language: String) async -> [RichMarkdownHighlightSpan] {
        await record(language)
        return []
    }

    private func record(_ language: String) {
        languages.append(language)
    }
}

/// `diagram` 언어를 담당한다. 두 렌더러 모두 식별자가 붙은 UIView를 화면에 올려 계층에서 찾을 수 있다.
@MainActor
private final class MarkerDiagramRenderer: RichMarkdownDiagramRendering {
    static let identifier = "receiving.stub.diagram"

    nonisolated let languages: Set<String> = ["diagram"]
    /// UIKit 렌더러가 만든 다이어그램 뷰 수.
    private(set) var created = 0

    static func markerView() -> UIView {
        let view = UIView()
        view.accessibilityIdentifier = identifier
        return view
    }

    func makeUIView(
        source: String,
        theme: RichMarkdownTheme,
        onSizeChange: @escaping @MainActor () -> Void
    ) -> UIView {
        created += 1
        return Self.markerView()
    }

    func updateUIView(_ view: UIView, source: String, theme: RichMarkdownTheme) -> Bool {
        view.accessibilityIdentifier == Self.identifier
    }

    func makeSwiftUIView(source: String, theme: RichMarkdownTheme) -> AnyView {
        AnyView(MarkerRepresentable().frame(height: 24))
    }
}

private struct MarkerRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        MarkerDiagramRenderer.markerView()
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

@MainActor
private func findMarker(in view: UIView) -> UIView? {
    if view.accessibilityIdentifier == MarkerDiagramRenderer.identifier { return view }
    for subview in view.subviews {
        if let found = findMarker(in: subview) { return found }
    }
    return nil
}

/// 수신 중이 아니면 하이라이트된다는 대조군. 이 블록의 하이라이트 요청이 오면 문서가 그려진 것이다.
private let closedSwiftBlock = "```swift\nlet a = 1\n```\n\n"

// MARK: - SwiftUI

@MainActor
@Suite(.serialized) struct CodeBlockReceivingSwiftUITests {
    private struct Harness: View {
        let markdown: String
        let streaming: RichMarkdownStreamingOptions?
        let codeBlocks: RichMarkdownCodeBlockOptions

        var body: some View {
            RichMarkdownView(markdown: markdown)
                .richMarkdownStreaming(streaming)
                .richMarkdownCodeBlocks(codeBlocks)
                .frame(width: 320, alignment: .topLeading)
        }
    }

    private let highlighter = RecordingHighlighter()
    private let diagram = MarkerDiagramRenderer()

    private func harness(_ markdown: String, streaming: RichMarkdownStreamingOptions?) -> Harness {
        Harness(
            markdown: markdown,
            streaming: streaming,
            codeBlocks: RichMarkdownCodeBlockOptions(highlighter: highlighter, diagram: diagram)
        )
    }

    private func host(_ harness: Harness) -> (UIHostingController<Harness>, UIWindow) {
        let controller = UIHostingController(rootView: harness)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return (controller, window)
    }

    private func waitUntil(
        _ controller: UIHostingController<Harness>,
        line: Int = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            controller.view.layoutIfNeeded()
        }
        try #require(condition(), "제한 시간 안에 조건이 충족돼야 한다 (호출 줄: \(line))")
    }

    /// 대조군 블록이 하이라이트를 요청할 때까지 기다린다. 같은 갱신에서 그려진 뒤 블록의 요청도 끝나도록 잠깐 더 돌린다.
    private func waitForControlBlock(_ controller: UIHostingController<Harness>, line: Int = #line) async throws {
        try await waitUntil(controller, line: line) { highlighter.languages.contains("swift") }
        try await Task.sleep(for: .milliseconds(100))
        controller.view.layoutIfNeeded()
    }

    @Test func streamingOpenFenceSkipsHighlighterUntilClosed() async throws {
        let markdown = "```python\nprint(1)\n```\n\n```swift\nlet a = 1"
        let (controller, window) = host(harness(markdown, streaming: .default))
        defer { window.isHidden = true }

        try await waitUntil(controller) { highlighter.languages.contains("python") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!highlighter.languages.contains("swift"), "수신 중인 코드 블록은 하이라이터를 부르지 않는다")

        controller.rootView = harness(markdown + "\n```", streaming: .default)
        try await waitUntil(controller) { highlighter.languages.contains("swift") }
    }

    @Test func streamingOpenDiagramFenceShowsDiagramAfterClose() async throws {
        let markdown = closedSwiftBlock + "```diagram\nA --> B"
        let (controller, window) = host(harness(markdown, streaming: .default))
        defer { window.isHidden = true }

        try await waitForControlBlock(controller)
        #expect(findMarker(in: controller.view) == nil, "수신 중인 다이어그램 펜스는 plain 본문이다")
        #expect(!highlighter.languages.contains("diagram"), "수신 중에는 하이라이터도 쓰지 않는다")

        controller.rootView = harness(markdown + "\n```", streaming: .default)
        try await waitUntil(controller) { findMarker(in: controller.view) != nil }
    }

    @Test func streamEndShowsDiagramForStillOpenFence() async throws {
        let markdown = closedSwiftBlock + "```diagram\nA --> B"
        let (controller, window) = host(harness(markdown, streaming: .default))
        defer { window.isHidden = true }

        try await waitForControlBlock(controller)
        #expect(findMarker(in: controller.view) == nil)

        controller.rootView = harness(markdown, streaming: nil)
        try await waitUntil(controller) { findMarker(in: controller.view) != nil }
    }

    @Test func staticOpenFenceUsesDiagramAndHighlighter() async throws {
        let (controller, window) = host(harness("```diagram\nA --> B", streaming: nil))
        defer { window.isHidden = true }
        try await waitUntil(controller) { findMarker(in: controller.view) != nil }

        controller.rootView = harness("```swift\nlet a = 1", streaming: nil)
        try await waitUntil(controller) { highlighter.languages.contains("swift") }
    }

    @Test func openFenceInsideQuoteFollowsReceivingRule() async throws {
        let markdown = closedSwiftBlock + "> ```diagram\n> A --> B"
        let (controller, window) = host(harness(markdown, streaming: .default))
        defer { window.isHidden = true }

        try await waitForControlBlock(controller)
        #expect(findMarker(in: controller.view) == nil, "인용 안이어도 tail이 닿은 열린 펜스는 수신 중이다")

        controller.rootView = harness(markdown, streaming: nil)
        try await waitUntil(controller) { findMarker(in: controller.view) != nil }
    }
}

// MARK: - UIKit

@MainActor
@Suite struct CodeBlockReceivingUIKitTests {
    private let highlighter = RecordingHighlighter()
    private let diagram = MarkerDiagramRenderer()

    private func makeView(_ markdown: String, streaming: RichMarkdownStreamingOptions?) -> RichMarkdownUIView {
        let view = RichMarkdownUIView(markdown: markdown)
        view.codeBlocks = RichMarkdownCodeBlockOptions(highlighter: highlighter, diagram: diagram)
        view.streaming = streaming
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        return view
    }

    private func waitUntil(
        _ view: RichMarkdownUIView,
        line: Int = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            view.layoutIfNeeded()
        }
        try #require(condition(), "제한 시간 안에 조건이 충족돼야 한다 (호출 줄: \(line))")
    }

    private func waitForRender(_ view: RichMarkdownUIView, line: Int = #line) async throws {
        try await waitUntil(view, line: line) { !view.model.hasOutstandingWork && !view.hasPendingRebuild }
    }

    /// 대조군 블록이 하이라이트를 요청할 때까지 기다린다. 같은 rebuild가 만든 뒤 블록의 요청도 끝나도록 잠깐 더 돌린다.
    private func waitForControlBlock(_ view: RichMarkdownUIView, line: Int = #line) async throws {
        try await waitForRender(view, line: line)
        try await waitUntil(view, line: line) { highlighter.languages.contains("swift") }
        try await Task.sleep(for: .milliseconds(100))
    }

    private func textViews(in view: UIView) -> [UITextView] {
        var found: [UITextView] = []
        if let textView = view as? UITextView { found.append(textView) }
        for subview in view.subviews { found.append(contentsOf: textViews(in: subview)) }
        return found
    }

    @Test func streamingOpenFenceSkipsHighlighterUntilClosed() async throws {
        let markdown = "```python\nprint(1)\n```\n\n```swift\nlet a = 1"
        let view = makeView(markdown, streaming: .default)
        try await waitForRender(view)
        try await waitUntil(view) { highlighter.languages.contains("python") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!highlighter.languages.contains("swift"), "수신 중인 코드 블록은 하이라이터를 부르지 않는다")

        view.markdown = markdown + "\n```"
        try await waitForRender(view)
        try await waitUntil(view) { highlighter.languages.contains("swift") }
    }

    @Test func streamingOpenDiagramFenceShowsDiagramAfterClose() async throws {
        let markdown = closedSwiftBlock + "```diagram\nA --> B"
        let view = makeView(markdown, streaming: .default)
        try await waitForControlBlock(view)
        #expect(findMarker(in: view) == nil, "수신 중인 다이어그램 펜스는 plain 본문이다")
        #expect(diagram.created == 0)
        #expect(!highlighter.languages.contains("diagram"), "수신 중에는 하이라이터도 쓰지 않는다")
        #expect(textViews(in: view).contains { $0.text == "A --> B" })

        view.markdown = markdown + "\n```"
        try await waitForRender(view)
        #expect(findMarker(in: view) != nil, "펜스가 닫히면 다이어그램으로 바뀐다")
        #expect(diagram.created == 1)
    }

    @Test func streamEndShowsDiagramForStillOpenFence() async throws {
        let view = makeView(closedSwiftBlock + "```diagram\nA --> B", streaming: .default)
        try await waitForControlBlock(view)
        #expect(findMarker(in: view) == nil)

        view.streaming = nil
        try await waitForRender(view)
        #expect(findMarker(in: view) != nil, "스트림이 끝나면 열린 펜스도 다이어그램으로 바뀐다")
        #expect(diagram.created == 1)
    }

    @Test func staticOpenFenceUsesDiagramAndHighlighter() async throws {
        let diagramView = makeView("```diagram\nA --> B", streaming: nil)
        try await waitForRender(diagramView)
        #expect(findMarker(in: diagramView) != nil, "정적 문서의 닫히지 않은 펜스는 다이어그램이다")

        let codeView = makeView("```swift\nlet a = 1", streaming: nil)
        try await waitForRender(codeView)
        try await waitUntil(codeView) { highlighter.languages.contains("swift") }
    }

    /// 수신 중 같은 언어 tick 사이에는 plain 코드 뷰를 자리에서 갱신한다. 다이어그램 뷰를 만들지 않는다.
    @Test func receivingTicksUpdatePlainCodeViewInPlace() async throws {
        let view = makeView("앞 문단\n\n```diagram\nA", streaming: .default)
        try await waitForRender(view)
        let codeBefore = try #require(view.blockStack.arrangedSubviews.last)
        let bodyBefore = try #require(textViews(in: codeBefore).first)

        for source in ["A --> B", "A --> B\nB --> C"] {
            view.markdown = "앞 문단\n\n```diagram\n\(source)"
            try await waitForRender(view)
            #expect(view.blockStack.arrangedSubviews.last === codeBefore, "수신 중에는 코드 블록 뷰를 다시 만들지 않는다")
            #expect(textViews(in: codeBefore).first === bodyBefore, "본문 UITextView도 그대로다")
            #expect(bodyBefore.text == source)
        }
        #expect(diagram.created == 0, "수신 중에는 다이어그램 뷰를 만들지 않는다")
        #expect(findMarker(in: view) == nil)
    }

    @Test func openFenceInsideQuoteFollowsReceivingRule() async throws {
        let markdown = closedSwiftBlock + "> ```diagram\n> A --> B"
        let view = makeView(markdown, streaming: .default)
        try await waitForControlBlock(view)
        #expect(findMarker(in: view) == nil, "인용 안이어도 tail이 닿은 열린 펜스는 수신 중이다")

        view.markdown = markdown + "\n> B --> C"
        try await waitForRender(view)
        #expect(findMarker(in: view) == nil, "인용 안 수신 중 tick도 plain 본문을 유지한다")
        #expect(textViews(in: view).contains { $0.text == "A --> B\nB --> C" })

        view.streaming = nil
        try await waitForRender(view)
        #expect(findMarker(in: view) != nil, "스트림이 끝나면 인용 안의 열린 펜스도 다이어그램으로 바뀐다")
        #expect(diagram.created == 1)
    }
}
