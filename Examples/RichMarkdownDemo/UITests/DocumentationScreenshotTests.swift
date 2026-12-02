import XCTest

/// README `## 스크린샷` 표에 넣을 이미지를 캡처한다.
///
/// 문서 갱신 때만 수동으로 돌린다 — CI에서는 환경 변수가 없어 skip된다.
/// 러너 프로세스에는 `TEST_RUNNER_` 접두사가 붙은 변수만 전달된다(접두사는 벗겨진다).
///
/// 보통은 `scripts/capture-readme-screenshots.sh [all|code-blocks]`로 돌린다. 스크립트가 아래 과정과
/// 첨부 이름 → `Docs/screenshots/<이름>.png` 교체까지 한다. `code-blocks`는
/// `testCaptureCodeBlockScreenshots`만 돌려 코드 블록 화면(09·10·14·15·16)만 바꾼다.
/// 손으로 돌릴 때는 테스트 메서드 하나를 지정한다(클래스 전체를 돌리면 코드 블록 화면이 두 번 찍힌다).
///
/// ```bash
/// # AGENTS.md에 따라 외장 작업 경로 agent_build_dir와 tmp/를 먼저 준비한다.
/// capture_path="$agent_build_dir/readme-screenshots-$(date +%Y%m%d-%H%M%S)"
/// TMPDIR="$agent_build_dir/tmp/" TEST_RUNNER_RICHMARKDOWN_CAPTURE_DOCS=1 xcodebuild test \
///   -project RichMarkdownDemo.xcodeproj -scheme RichMarkdownDemo \
///   -destination 'platform=iOS Simulator,name=iPhone 16 Pro,OS=18.6' \
///   -parallel-testing-enabled NO \
///   -only-testing:RichMarkdownDemoUITests/DocumentationScreenshotTests/testCaptureReadmeScreenshots \
///   -resultBundlePath "$capture_path.xcresult" \
///   > "$agent_build_dir/readme-screenshots.log" 2>&1
/// xcrun xcresulttool export attachments --path "$capture_path.xcresult" \
///   --output-path "$capture_path"
/// # manifest.json의 suggestedHumanReadableName으로 파일명을 되돌린 뒤
/// # 원본 픽셀 크기를 유지해 Docs/screenshots/에 넣는다. 표시 폭은 README에서 정한다.
/// xcrun simctl shutdown all
/// ```
final class DocumentationScreenshotTests: XCTestCase {
    private var capturesDocumentation: Bool {
        ProcessInfo.processInfo.environment["RICHMARKDOWN_CAPTURE_DOCS"] == "1"
    }

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testCaptureReadmeScreenshots() throws {
        try XCTSkipUnless(capturesDocumentation, "문서 갱신 전용 — RICHMARKDOWN_CAPTURE_DOCS=1")

        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.navigationBars["RichMarkdown Demo"].waitForExistence(timeout: 30))

        captureChatScreens(app)
        captureUIKitChat(app)
        captureBlockEditor(app)
        // SSE 화면은 정지컷 대신 GIF를 쓴다 — scripts/capture-sse-gifs.sh 참고.
        captureCodeBlockExtension(app)
        captureAttachmentDemo(app)
        // 받는 중 상태는 실행 인자로 다시 띄워야 해서 마지막에 찍는다.
        captureReceivingCodeBlock()
    }

    /// 코드 블록 확장 화면만 다시 찍는다 (09·10·14·15·16).
    @MainActor
    func testCaptureCodeBlockScreenshots() throws {
        try XCTSkipUnless(capturesDocumentation, "문서 갱신 전용 — RICHMARKDOWN_CAPTURE_DOCS=1")

        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.navigationBars["RichMarkdown Demo"].waitForExistence(timeout: 30))

        captureCodeBlockExtension(app)
        captureReceivingCodeBlock()
    }

    // MARK: - 화면별 캡처

    @MainActor
    private func captureChatScreens(_ app: XCUIApplication) {
        app.buttons["AI 챗봇 (SwiftUI)"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["AI 챗봇"].waitForExistence(timeout: 30))
        // 첫 화면(인라인 + 블록 수식)이 렌더될 때까지 기다린다.
        XCTAssertTrue(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "원의 넓이는"))
                .firstMatch.waitForExistence(timeout: 30)
        )
        capture(named: "01-math")

        // 복합 수식 답변은 케이스 라벨을 내비게이션 바 바로 아래에 세워 설명·수식·목록을 한 화면에 담는다.
        alignComplexMathCase(app, below: app.navigationBars["AI 챗봇"])
        capture(named: "11-complex-math-swiftui")

        // 고정 swipe 횟수는 앞 fixture 길이에 따라 헤딩을 지나친다. "헤딩 2"를 바 아래에 세워
        // 헤딩·인라인 강조·리스트·인용·구분선을 한 화면에 담는다.
        let heading = app.staticTexts["헤딩 2"].firstMatch
        scroll(app, until: app.staticTexts["헤딩 · 리스트 · 인용 · 구분선 · 링크"])
        align(app, heading, toY: app.navigationBars["AI 챗봇"].frame.maxY + 12)
        capture(named: "02-markdown")

        scroll(app, until: app.staticTexts["GFM 표 · 정렬 · 인라인 콘텐츠"])
        capture(named: "03-table")

        app.navigationBars["AI 챗봇"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["RichMarkdown Demo"].waitForExistence(timeout: 30))
    }

    /// SwiftUI와 같은 fixture를 `RichMarkdownUIView` 셀로 그린 화면에서 복합 수식을 비교한다.
    @MainActor
    private func captureUIKitChat(_ app: XCUIApplication) {
        app.buttons["AI 챗봇 (UIKit)"].firstMatch.tap()
        let navigationBar = app.navigationBars["UIKit 네이티브"]
        XCTAssertTrue(navigationBar.waitForExistence(timeout: 30))
        alignComplexMathCase(app, below: navigationBar)
        capture(named: "12-complex-math-uikit")

        navigationBar.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["RichMarkdown Demo"].waitForExistence(timeout: 30))
    }

    @MainActor
    private func captureBlockEditor(_ app: XCUIApplication) {
        app.buttons["블록 편집 (Notion 스타일)"].firstMatch.tap()
        XCTAssertTrue(app.textViews["blockDocumentTextView"].waitForExistence(timeout: 30))
        capture(named: "04-block-editor")

        app.navigationBars["블록 편집"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["RichMarkdown Demo"].waitForExistence(timeout: 30))
    }

    @MainActor
    private func captureCodeBlockExtension(_ app: XCUIApplication) {
        app.buttons["코드 블록 확장 (Mermaid · Prism)"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["코드 블록 확장"].waitForExistence(timeout: 30))

        waitForDiagramRender(app)

        // 처음 화면 그대로 — 제목·설명 아래 mermaid 헤더의 복사·코드·미리 보기 버튼과 다이어그램.
        capture(named: "14-mermaid-controls-preview")

        // 코드 버튼을 누르면 같은 자리에서 원문으로 바뀐다.
        let controls = app.descendants(matching: .any)["rich-markdown.diagram.controls"].firstMatch
        XCTAssertTrue(controls.waitForExistence(timeout: 10), "다이어그램 조작 버튼 묶음이 없다")
        controls.buttons["코드"].tap()
        let flowchartSource = app.staticTexts
            .containing(NSPredicate(format: "label CONTAINS %@", "flowchart TD"))
            .firstMatch
        XCTAssertTrue(flowchartSource.waitForExistence(timeout: 10), "코드 모드의 Mermaid 원문이 없다")
        capture(named: "15-mermaid-controls-source")

        // 미리 보기로 돌아오면 다이어그램을 다시 그린다.
        controls.buttons["미리 보기"].tap()
        XCTAssertTrue(flowchartSource.waitForNonExistence(timeout: 10), "미리 보기로 돌아오지 않았다")
        waitForDiagramRender(app)

        // flowchart는 높이 699pt라 본문 영역(727pt)에 딱 들어간다. 언어 라벨을 본문 맨 위에
        // 세우면 헤더·버튼부터 마지막 노드까지 한 화면에 담긴다. 미리 보기 버튼의 선택 배경(28pt)이
        // 라벨보다 위로 6pt 나와 세그먼트 배경에 가려지므로 그만큼 내려 세운다.
        let top = contentTop(app)
        let mermaidLabel = app.staticTexts
            .matching(NSPredicate(format: "label == %@", "mermaid"))
            .element(boundBy: 0)
        align(app, mermaidLabel, toY: top + 6)
        capture(named: "09-mermaid")

        // Prism이 색을 입힌 코드 블록으로 내려간다. swift 라벨을 맨 위에 세우면 swift·bash·
        // json·python 네 블록이 한 화면에 들어온다.
        let swiftCode = app.staticTexts
            .containing(NSPredicate(format: "label CONTAINS %@", "func rerank"))
            .firstMatch
        XCTAssertTrue(swiftCode.waitForExistence(timeout: 30), "Swift 코드 블록을 찾지 못했다")
        scroll(app, until: swiftCode)
        align(app, app.staticTexts["swift"].firstMatch, toY: top)
        capture(named: "10-highlight")

        app.navigationBars["코드 블록 확장"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["RichMarkdown Demo"].waitForExistence(timeout: 30))
    }

    /// 스트리밍이 첫 mermaid 펜스 안쪽까지만 도착한 상태(`-codeblockReceiving`). 받는 중인 블록은
    /// 다이어그램 대신 원문으로 그려진다.
    @MainActor
    private func captureReceivingCodeBlock() {
        let app = XCUIApplication()
        app.launchArguments += ["-codeblockReceiving"]
        app.launch()
        XCTAssertTrue(app.navigationBars["RichMarkdown Demo"].waitForExistence(timeout: 30))
        app.buttons["코드 블록 확장 (Mermaid · Prism)"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["코드 블록 확장"].waitForExistence(timeout: 30))

        let source = app.staticTexts
            .containing(NSPredicate(format: "label CONTAINS %@", "flowchart TD"))
            .firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 30), "받는 중인 Mermaid 원문이 없다")
        XCTAssertFalse(app.webViews.firstMatch.exists, "받는 중인데 다이어그램 WebView가 있다")
        capture(named: "16-code-block-receiving")
    }

    @MainActor
    private func captureAttachmentDemo(_ app: XCUIApplication) {
        app.buttons["수식 Attachment (읽기 전용)"].firstMatch.tap()
        let document = app.textViews["attachmentDemoTextView"]
        XCTAssertTrue(document.waitForExistence(timeout: 30))
        capture(named: "05-attachment-hand-built")

        // MarkdownStyler 모드 — 인용 바·체크박스·칩이 함께 보인다.
        // 본문이 하나의 UITextView라 개별 줄을 element로 찾을 수 없어 고정 횟수로 스크롤한다.
        app.buttons["MarkdownStyler"].firstMatch.tap()
        XCTAssertTrue(document.waitForExistence(timeout: 10))
        for _ in 0..<4 { document.swipeUp() }
        capture(named: "06-attachment-styler")
    }

    // MARK: - 헬퍼

    /// Mermaid는 WKWebView에서 그려진다. 렌더가 끝나면 안내 문구가 사라진다.
    @MainActor
    private func waitForDiagramRender(_ app: XCUIApplication) {
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 60), "다이어그램 WebView가 없다")
        let loading = app.staticTexts["Mermaid 다이어그램을 그리는 중입니다."]
        XCTAssertTrue(loading.waitForNonExistence(timeout: 60), "다이어그램 렌더가 끝나지 않았다")
    }

    /// `exists`는 화면 밖 요소도 참이다 (LazyVStack이 a11y tree에 올린다).
    /// 스크린샷은 눈에 보여야 하므로 `isHittable`을 기준으로 스크롤한다.
    @MainActor
    private func scroll(_ app: XCUIApplication, until element: XCUIElement) {
        for _ in 0..<25 where !element.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(element.isHittable, "스크롤 후에도 화면에 보이지 않는다")
    }

    /// «복합 수식 · array · underbrace» 케이스 라벨을 `navigationBar` 바로 아래로 끌어온다.
    @MainActor
    private func alignComplexMathCase(_ app: XCUIApplication, below navigationBar: XCUIElement) {
        let caseLabel = app.staticTexts["복합 수식 · array · underbrace"].firstMatch
        XCTAssertTrue(caseLabel.waitForExistence(timeout: 30), "복합 수식 케이스 라벨이 없다")
        scroll(app, until: caseLabel)
        align(app, caseLabel, toY: navigationBar.frame.maxY + 12)
    }

    /// 세그먼트 컨트롤 아래, 실제 본문이 시작하는 y.
    ///
    /// 컨트롤 프레임 자체보다 조금 낮춰 잡는다 — 컨트롤을 감싼 배경이 프레임보다 아래까지
    /// 내려와 언어 라벨 윗부분을 덮는다. 더 낮추면 699pt짜리 flowchart 아래가 화면 밖으로 밀린다.
    @MainActor
    private func contentTop(_ app: XCUIApplication) -> CGFloat {
        app.segmentedControls.firstMatch.frame.maxY + 12
    }

    /// `element`의 상단이 `targetY`에 오도록 스크롤한다.
    ///
    /// `swipeUp()`은 관성 때문에 멈추는 위치를 정할 수 없어 다이어그램·코드 블록이 반쯤 잘린
    /// 채로 찍힌다. 프레임을 읽어 모자란 만큼만 끌어당기는 보정 루프를 쓴다. 실측 두 가지를
    /// 지킨다 — 드래그 끝에서 손가락을 붙잡아 fling을 죽이고(85pt 요청 → 75pt 이동),
    /// 화면 오른쪽 끝은 피한다(스크롤 인디케이터를 직접 잡아 방향이 뒤집힌다).
    @MainActor
    private func align(
        _ app: XCUIApplication,
        _ element: XCUIElement,
        toY targetY: CGFloat,
        tolerance: CGFloat = 8
    ) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "정렬할 요소가 없다")
        for _ in 0..<8 {
            let delta = element.frame.minY - targetY
            guard abs(delta) > tolerance else { return }
            // 손가락이 처음 10pt 정도는 touch slop으로 먹힌다. 그만큼 더 끈다.
            let step = min(max(delta + (delta > 0 ? 10 : -10), -380), 380)
            let start = app.coordinate(
                withNormalizedOffset: CGVector(dx: 0.5, dy: step > 0 ? 0.80 : 0.30)
            )
            start.press(
                forDuration: 0.1,
                thenDragTo: start.withOffset(CGVector(dx: 0, dy: -step)),
                withVelocity: .slow,
                thenHoldForDuration: 0.5
            )
        }
        XCTAssertLessThanOrEqual(
            abs(element.frame.minY - targetY), tolerance * 2, "정렬이 수렴하지 않았다"
        )
    }

    @MainActor
    private func capture(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
