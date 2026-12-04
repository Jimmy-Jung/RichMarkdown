import Combine
import UIKit
// RichMarkdownTheme의 SwiftUI.Color를 UIColor로 변환하기 위해서만 쓴다. 뷰 계층은 순수 UIKit이다.
import SwiftUI
import RichMarkdownCore

/// UIKit 네이티브 렌더러. SwiftUI 호스팅 래퍼가 아니다.
///
/// 파싱(`RichMarkdownCore`), 수식 raster(`MathRenderService`), generation 관리
/// (`RichMarkdownRenderModel`)는 `RichMarkdownView`와 동일한 경로를 공유하고
/// 이 타입은 뷰 계층만 담당한다.
///
/// ```swift
/// let view = RichMarkdownUIView(markdown: message)
/// view.theme = .default
/// view.onContentSizeChange = { [weak cell] in cell?.invalidateIntrinsicContentSize() }
/// ```
public final class RichMarkdownUIView: UIView {
    /// public ingress에서 한 번 제한한 canonical 입력이다. 과대 원문을 뷰 수명 동안
    /// 보관하지 않고, getter도 실제로 렌더링되는 안전한 텍스트만 반환한다.
    private var boundedMarkdown: InputLimits.BoundedInput

    public var markdown: String {
        get { boundedMarkdown.text }
        set {
            let bounded = InputLimits.bound(newValue)
            guard bounded != boundedMarkdown else { return }
            boundedMarkdown = bounded
            submit()
        }
    }

    /// opt-in dollar 수식 범위. 바뀌면 다시 파싱한다.
    public var dollarMath: LatexDollarMathOptions {
        didSet { if dollarMath != oldValue { submit() } }
    }

    /// `dollarMath`의 `.single` 비트. 기존 Bool API 호환.
    public var parsesDollarMath: Bool {
        get { dollarMath.contains(.single) }
        set { dollarMath = newValue ? dollarMath.union(.single) : dollarMath.subtracting(.single) }
    }

    public var theme: RichMarkdownTheme {
        didSet {
            guard theme != oldValue else { return }
            // Request에 실리지 않는 변경(인용 바 색 등)은 model이 같은 요청으로 보고
            // dedupe해 게시가 없다. 색·폰트 반영은 rebuild 몫이므로 직접 예약한다.
            scheduleRebuild()
            submit()
        }
    }

    /// 코드 블록 확장(신택스 하이라이터·다이어그램 렌더러). 기본값은 확장 없음이다.
    /// parse 요청은 바꾸지 않으므로 `submit()`은 부르지 않는다.
    public var codeBlocks: RichMarkdownCodeBlockOptions = .none {
        didSet {
            guard codeBlocks != oldValue else { return }
            scheduleRebuild()
        }
    }

    /// 스트리밍 표시 옵션. 꼬리 페이드·미닫힌 마크 억제·tail 텍스트 블록 in-place 갱신을 켠다.
    /// parse 요청은 바꾸지 않으므로 `submit()`은 부르지 않는다. 스트림이 끝나면 `nil`로 되돌린다.
    public var streaming: RichMarkdownStreamingOptions? {
        didSet {
            guard streaming != oldValue else { return }
            streamEndPending = oldValue != nil && streaming == nil
            scheduleRebuild()
        }
    }

    /// 스트림이 끝났지만 최신 markdown의 문서를 아직 그리지 않았다. 마지막 flush와 `streaming = nil`이
    /// 같은 turn에 오면 끝 글자를 담은 문서는 스트림이 끝난 뒤 게시된다 — 그 문서까지는 스트리밍처럼
    /// 블록을 자리에서 갱신한다.
    private var streamEndPending = false

    /// 블록 재구성으로 높이가 바뀔 때 호출된다.
    /// 수식 이미지 hydration은 최초 레이아웃 뒤에 오므로, 셀 재사용 환경에서는
    /// 여기서 셀의 self-sizing 재측정을 요청해야 한다.
    public var onContentSizeChange: (() -> Void)?

    /// 테스트에서 idle 판정(`hasOutstandingWork`)에 쓴다.
    let model = RichMarkdownRenderModel()
    /// 테스트에서 블록 구성 검증에 쓴다.
    let blockStack: UIStackView = {
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }()

    private var cancellable: AnyCancellable?
    private var rebuildScheduled = false
    private var contentSizeChangeScheduled = false

    /// 마지막 rebuild가 만든 블록별 뷰. 같은 값으로 다시 게시되면 재사용한다.
    private struct RenderedBlock {
        let block: ParsedBlock
        let view: UIView
        /// 이 블록이 수식 이미지 사전에서 찾아 쓴 개수. hydration 게시로 이 수가 바뀌면
        /// attributed string이 달라지므로 뷰를 다시 만들어야 한다.
        let mathImageCount: Int
        /// 이 블록에 적용된 스트리밍 tail 옵션. tail이 아니게 되거나 스트림이 끝나면 다시 그린다.
        let tail: RichMarkdownStreamingOptions?
    }

    /// 블록 뷰 재사용 판정용 겉모습 식별자.
    ///
    /// 해석된 `UIFont`를 그대로 담아 Dynamic Type·Bold Text 같은 trait 변화를 값 비교로
    /// 잡는다. 텍스트 색은 resolved RGBA다 — 다크 모드 전환이 여기서 잡힌다.
    /// `theme` 자체도 담는다: 인용 바 색처럼 Request에 실리지 않는 필드가 바뀌면
    /// 파생 폰트·색만으로는 구별되지 않는다.
    private struct AppearanceKey: Equatable {
        let theme: RichMarkdownTheme
        let bodyFont: UIFont
        let codeFont: UIFont
        let textColorRGBA: UInt32
        let displayScale: CGFloat
        /// 하이라이터·다이어그램 렌더러 교체는 코드 블록 뷰를 다시 만들어야 반영된다.
        let codeBlocks: RichMarkdownCodeBlockOptions
    }

    private var renderedBlocks: [RenderedBlock] = []
    private var renderedAppearance: AppearanceKey?
    /// 마지막 rebuild가 블록에 넘긴 수식 이미지 사전. in-place 갱신은 이것과 새 사전을 비교해
    /// raster 준비 여부가 바뀐 수식이 든 셀·자식만 다시 채운다.
    private var renderedImages: [MathSegment: RenderedMath] = [:]

    /// 원문 fallback 전용 재사용 뷰.
    ///
    /// 교체 제출(편집·셀 재사용)과 첫 parse 전 누적은 갱신마다 fallback 게시(`document == nil`)를
    /// 거치므로, 그때마다 `UITextView`(TextKit 스택 통째)를 만들고 버리지 않도록 인스턴스 하나를
    /// 유지하고 attributed string만 바꾼다. 스트리밍 append는 이 경로를 거치지 않는다.
    /// 텍스트 레이아웃 비용 자체는 남는다 — 내용이 실제로 바뀌므로 피할 수 없다.
    private lazy var fallbackTextView: RichMarkdownTextView = Self.textView(NSAttributedString())

    /// 테스트의 조건 기반 idle 대기용 상태다. 외부 API 계약은 아니다.
    var hasPendingRebuild: Bool { rebuildScheduled || contentSizeChangeScheduled }

    public init(markdown: String = "", parsesDollarMath: Bool = false, theme: RichMarkdownTheme = .default) {
        self.boundedMarkdown = InputLimits.bound(markdown)
        self.dollarMath = LatexDollarMathOptions(parsesDollarMath: parsesDollarMath)
        self.theme = theme
        super.init(frame: .zero)
        setUp()
    }

    /// dollar 수식 범위를 조합해 켠다. `[.single, .inlineDouble]`이면 문장 안 `$$...$$`도 inline 수식이다.
    public init(markdown: String = "", dollarMath: LatexDollarMathOptions, theme: RichMarkdownTheme = .default) {
        self.boundedMarkdown = InputLimits.bound(markdown)
        self.dollarMath = dollarMath
        self.theme = theme
        super.init(frame: .zero)
        setUp()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("RichMarkdownUIView는 코드로만 생성한다")
    }

    private func setUp() {
        addSubview(blockStack)
        NSLayoutConstraint.activate([
            blockStack.topAnchor.constraint(equalTo: topAnchor),
            blockStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            blockStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            blockStack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // objectWillChange는 변경 직전에 오므로 rebuild를 다음 MainActor hop으로 미룬다.
        // 같은 요청의 게시 3회(document, mathImages 초기화, hydration)를 1회로 합친다.
        cancellable = model.objectWillChange.sink { [weak self] _ in
            self?.scheduleRebuild()
        }

        if #available(iOS 17.0, *) {
            registerForTraitChanges(
                [
                    UITraitPreferredContentSizeCategory.self,
                    UITraitUserInterfaceStyle.self,
                    UITraitDisplayScale.self,
                ]
            ) { (view: Self, _: UITraitCollection) in
                view.submit()
            }
        }

        // 초기 렌더는 worker 게시를 기다리지 않는다. `submit`이 동기 갱신한 제한된
        // fallback을 바로 구성해 빈 UIView가 한 프레임 보이지 않게 한다.
        submit(showFallbackImmediately: true)
    }

    /// iOS 16 배포 타깃용 경로. iOS 17+는 `registerForTraitChanges`가 담당한다.
    @available(iOS, deprecated: 17.0)
    public override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if #unavailable(iOS 17.0) {
            submit()
        }
    }

    // MARK: - Render request

    private func submit(showFallbackImmediately: Bool = false) {
        model.submit(currentRequest)

        // 초기 setup에서만 worker 게시 이전 fallback을 즉시 구성한다. 이후 property
        // setter는 coalesced rebuild를 써서 self-sizing callback이 스크롤 중 동기로
        // 재진입하지 않게 한다.
        if showFallbackImmediately {
            rebuildImmediately()
        }
    }

    private var currentRequest: RichMarkdownRenderModel.Request {
        RichMarkdownRenderModel.Request(
            boundedInput: boundedMarkdown,
            dollarMath: dollarMath,
            pointSize: bodyUIFont.pointSize,
            colorRGBA: UIColor(theme.textColor).resolvedColor(with: traitCollection).rgbaValue,
            displayScale: displayScale,
            // 블록 수식은 벡터 뷰(BlockMathVectorView)로 그린다 — raster를 요청하지 않는다.
            rastersDisplayMath: false
        )
    }

    /// 테마 폰트는 항상 뷰의 `traitCollection`으로 해석한다. 앰비언트(앱 전역) trait을
    /// 쓰면 `traitOverrides`를 건 뷰에서 색·displayScale만 따라오고 글자 크기는 안 따라온다.
    private var bodyUIFont: UIFont {
        theme.bodyFont.resolvedUIFont(compatibleWith: traitCollection)
    }

    private var codeUIFont: UIFont {
        theme.codeFont.resolvedUIFont(compatibleWith: traitCollection)
    }

    /// window에 붙기 전에는 trait의 displayScale이 0일 수 있다.
    private var displayScale: CGFloat {
        let scale = traitCollection.displayScale
        return scale > 0 ? scale : 2
    }

    private func scheduleRebuild() {
        guard !rebuildScheduled else { return }
        rebuildScheduled = true
        Task { @MainActor [weak self] in
            guard let self, self.rebuildScheduled else { return }
            self.rebuildScheduled = false
            self.rebuild()
        }
    }

    private func rebuildImmediately() {
        // `objectWillChange`가 같은 turn에 예약한 rebuild는 취소한다. 초기 fallback은
        // 지금 그렸으므로 다음 MainActor hop에서 같은 계층을 또 만들 필요가 없다.
        rebuildScheduled = false
        rebuild()
    }

    private func rebuild() {
        let signpostState = RichMarkdownSignposts.rebuild.beginInterval("rebuild")
        defer { RichMarkdownSignposts.rebuild.endInterval("rebuild", signpostState) }

        if let document = model.document {
            // 문서는 같아도 theme/color/scale 요청이 바뀌면 새 raster가 필요하다.
            // `imageRequest`가 일치할 때만 이전 bitmap을 쓴다.
            // markdown만 다른 stale 이미지(스트리밍 append)는 계속 쓴다 — raster key는
            // latex source 기준이라 문서 안 위치와 무관하다. 색·폰트·scale이 바뀌면 버린다.
            let images = model.imageRequest?.matchesRasterConfiguration(of: currentRequest) == true
                ? model.mathImages : [:]
            // 보이는 것이 그대로인 재게시(스트리밍 append의 원문 게시, 같은 문서 parse)는 높이 무효화와
            // 크기 콜백을 건너뛴다 — 소비자가 tick마다 강제 레이아웃하지 않게 한다.
            let changed = rebuildBlocks(document.blocks, images: images)
            if model.parseIdentity == currentRequest.parseIdentity { streamEndPending = false }
            guard changed else { return }
        } else {
            // 최신 원문 fallback 즉시 표시 (DEVELOPMENT.md §4).
            //
            // `renderedBlocks`는 비우지 않는다. 스트리밍 append는 model이 문서를 유지해
            // (제출 알림은 와도 `document`가 남는다) 이 단계를 거치지 않지만, 교체(편집·셀 재사용)와
            // 첫 parse 전 누적은 거친다. 뷰 인스턴스를 살려 두고 계층에서만 떼어, parse가 끝난 다음
            // 게시에서 값이 같은 앞쪽 블록을 그대로 되돌린다.
            //
            // 폰트·색은 매번 현재 값으로 다시 만든다 — fallback 표시 중의 테마·trait
            // 변경도 이 대입이 흡수한다.
            //
            // 문서를 버린 교체 제출은 끝난 스트림의 연속이 아니다.
            streamEndPending = false
            fallbackTextView.attributedText = NSAttributedString(
                string: model.fallbackMarkdown,
                attributes: [
                    .font: bodyUIFont,
                    .foregroundColor: UIColor(theme.textColor),
                ]
            )
            // reusedCount 1: 직전 프레임도 fallback이었다면(첫 parse 전 연속 누적) 계층 조작이 없다.
            setBlockViews([fallbackTextView], reusedCount: 1)
        }

        invalidateIntrinsicContentSize()
        scheduleContentSizeChange()
    }

    /// 블록 단위 재사용. `ParsedBlock`이 `Hashable`이라 값 비교로 판단한다.
    ///
    /// 스트리밍 입력은 append 중심이라 앞쪽 블록이 안정적이다. 값이 처음 달라지는
    /// index부터 뒤쪽 전부를 새로 만든다(suffix 교체). 중간 삽입 diff(LCS)는 복잡도
    /// 대비 이득이 없어 구현하지 않는다.
    ///
    /// 새 뷰·in-place 갱신·계층 변경이 하나라도 있으면 true다.
    private func rebuildBlocks(_ blocks: [ParsedBlock], images: [MathSegment: RenderedMath]) -> Bool {
        let appearance = currentAppearance
        // 폰트·색·scale이 바뀌면 모든 블록의 attributed string이 달라진다.
        let reusable = appearance == renderedAppearance ? renderedBlocks : []
        let lastIndex = blocks.count - 1

        var rendered: [RenderedBlock] = []
        rendered.reserveCapacity(blocks.count)
        // 앞에서부터 뷰 identity가 바뀌지 않은 연속 길이. `setBlockViews`는 이 구간의 계층을 건드리지 않는다.
        var stableCount = 0
        var stablePrefix = true
        var updatedInPlace = false

        for (index, block) in blocks.enumerated() {
            let tail = index == lastIndex ? streaming : nil
            let mathCount = mathImageCount(block, images: images)

            if index < reusable.count {
                let previous = reusable[index]
                if previous.block == block, previous.mathImageCount == mathCount,
                   previous.tail == tail || Self.ignoresStreamingTail(block, view: previous.view, tail: tail) {
                    rendered.append(previous)
                    if stablePrefix { stableCount += 1 }
                    continue
                }
                // 스트리밍 중에는 같은 종류의 블록을 새로 만들지 않고 내용만 바꾼다. tick마다
                // `UITextView`를 버리지 않으며, 표·코드·목록·인용처럼 뷰가 여럿인 블록도 셀·본문만
                // 갱신한다 (2026-09-15 iPad Pro 실측: 표를 스트리밍하는 구간에서 tick마다 셀
                // UITextView 12개를 재생성해 hitch가 집중됐다). 앞 블록이 모두 그대로인 일반적인
                // tick에서는 계층 조작이 없어 읽던 문단의 VoiceOver 포커스도 유지된다.
                // 스트림이 끝난 뒤에도 최신 문서를 그릴 때까지는 이 경로로 페이드·숨긴 마크를 걷고 끝 글자를 반영한다.
                if streaming != nil || streamEndPending,
                   updateBlockInPlace(previous.view, from: previous.block, to: block, images: images, tail: tail) {
                    updatedInPlace = true
                    rendered.append(
                        RenderedBlock(block: block, view: previous.view, mathImageCount: mathCount, tail: tail)
                    )
                    if stablePrefix { stableCount += 1 }
                    continue
                }
            }

            stablePrefix = false
            rendered.append(
                RenderedBlock(
                    block: block,
                    view: blockView(block, images: images, tail: tail),
                    mathImageCount: mathCount,
                    tail: tail
                )
            )
        }

        // 새로 만든 뷰는 계층 변경으로 잡힌다.
        let hierarchyChanged = setBlockViews(rendered.map(\.view), reusedCount: stableCount)
        renderedBlocks = rendered
        renderedAppearance = appearance
        renderedImages = images
        return updatedInPlace || hierarchyChanged
    }

    /// tail만 바뀐 경우(스트림 종료, 뒤에 블록이 붙음) `view`를 그대로 둬도 되는 블록인가.
    ///
    /// 표 셀·블록 수식·구분선은 꼬리 표시(마지막 글자 페이드·미닫힌 강조 숨김)를 받지 않는다.
    /// 코드 블록은 수신 상태가 그대로일 때만이다 — 다시 만들면 하이라이트를 다시 돌리고 다이어그램은
    /// WKWebView를 새로 띄운다. 수신 상태가 바뀌었으면(스트림이 끝나거나 tail에서 벗어남) 수신 중에 만든
    /// plain 본문을 다이어그램·하이라이트로 바꿔야 한다. 중첩 블록은 이전 tail을 보관하지 않으므로 뷰가
    /// 기록한 상태(`CodeBlockContainerView.isReceiving`)와 비교한다.
    private static func ignoresStreamingTail(
        _ block: ParsedBlock,
        view: UIView,
        tail: RichMarkdownStreamingOptions?
    ) -> Bool {
        switch block {
        case .codeBlock(_, _, let fence):
            guard let container = view as? CodeBlockContainerView else { return false }
            return container.isReceiving == fence.isReceiving(hasStreamingTail: tail != nil)
        case .table, .blockMath, .thematicBreak:
            return true
        case .paragraph, .heading, .blockQuote, .unorderedList, .orderedList:
            return false
        }
    }

    /// 같은 종류의 블록이면 기존 뷰의 내용만 바꾸고 true. 표의 행, 목록의 항목, 인용의 자식이 끝에
    /// 늘어나면 늘어난 것만 만들어 붙인다. 구조(언어·열 수·정렬)가 달라지거나 줄어들면 false — 호출자가
    /// 그 블록 하나만 새로 만든다. 스트리밍 append에서는 거의 모든 tick이 이 경로다.
    private func updateBlockInPlace(
        _ view: UIView,
        from previous: ParsedBlock,
        to block: ParsedBlock,
        images: [MathSegment: RenderedMath],
        tail: RichMarkdownStreamingOptions?
    ) -> Bool {
        switch (previous, block) {
        case (.paragraph, .paragraph(let runs)):
            guard let textView = view as? RichMarkdownTextView else { return false }
            configure(textView, runs: runs, images: images, font: bodyUIFont, tail: tail)
            return true

        case (.heading(let previousLevel, _), .heading(let level, let runs)) where previousLevel == level:
            guard let textView = view as? RichMarkdownTextView else { return false }
            configure(
                textView,
                runs: runs,
                images: images,
                font: theme.headingFont(level: level).resolvedUIFont(compatibleWith: traitCollection),
                tail: tail
            )
            return true

        case (.codeBlock(let previousLanguage, _, _), .codeBlock(let language, let code, let fence))
            where previousLanguage == language:
            return updateCodeBlock(
                view,
                language: language,
                code: code,
                isReceiving: fence.isReceiving(hasStreamingTail: tail != nil)
            )

        case (.table(let previousTable), .table(let table)):
            return updateTable(view, from: previousTable, to: table, images: images)

        case (.blockQuote(let previousChildren), .blockQuote(let children)):
            guard let row = view as? UIStackView, row.arrangedSubviews.count == 2,
                  let stack = row.arrangedSubviews[1] as? UIStackView
            else { return false }
            return updateChildren(stack, from: previousChildren, to: children, images: images, tail: tail)

        case (.unorderedList(let previousItems), .unorderedList(let items)):
            return updateListItems(view, start: nil, from: previousItems, to: items, images: images, tail: tail)

        case (.orderedList(let previousStart, let previousItems), .orderedList(let start, let items))
            where previousStart == start:
            return updateListItems(view, start: start, from: previousItems, to: items, images: images, tail: tail)

        default:
            return false
        }
    }

    /// 컨테이너(인용·목록 항목)의 자식을 자리에서 갱신하고, 끝에 늘어난 자식만 새로 만들어 붙인다.
    /// 하나라도 실패하면 false — 호출자가 컨테이너 전체를 새로 만들므로 앞선 부분 갱신은 그대로 버려진다.
    private func updateChildren(
        _ stack: UIStackView,
        from previous: [ParsedBlock],
        to children: [ParsedBlock],
        images: [MathSegment: RenderedMath],
        tail: RichMarkdownStreamingOptions?
    ) -> Bool {
        guard children.count >= previous.count, stack.arrangedSubviews.count == previous.count else {
            return false
        }
        for (index, (old, new)) in zip(previous, children).enumerated() {
            let isLast = index == children.count - 1
            // 값이 같고 수식 hydration도 그대로인 자식은 바뀔 수 있는 것이 없다. 마지막 자식은 tail
            // 표시가, 직전 마지막 자식은 tail에서 벗어나 페이드(코드 블록은 수신 상태)가 바뀔 수 있어 갱신한다.
            let tailMayChange = (isLast || index == previous.count - 1)
                && !Self.ignoresStreamingTail(new, view: stack.arrangedSubviews[index], tail: isLast ? tail : nil)
            if old == new, !tailMayChange, !mathHydrationChanged(new, images: images) { continue }
            guard updateBlockInPlace(
                stack.arrangedSubviews[index],
                from: old,
                to: new,
                images: images,
                tail: isLast ? tail : nil
            ) else { return false }
        }
        for index in previous.count..<children.count {
            let isLast = index == children.count - 1
            stack.addArrangedSubview(blockView(children[index], images: images, tail: isLast ? tail : nil))
        }
        return true
    }

    /// 목록 항목을 자리에서 갱신하고 끝에 늘어난 항목만 붙인다. 순서 목록의 번호는 `start + index`라
    /// 항목이 늘어도 기존 항목의 번호는 그대로다.
    private func updateListItems(
        _ view: UIView,
        start: Int?,
        from previous: [[ParsedBlock]],
        to items: [[ParsedBlock]],
        images: [MathSegment: RenderedMath],
        tail: RichMarkdownStreamingOptions?
    ) -> Bool {
        guard let list = view as? UIStackView, items.count >= previous.count,
              list.arrangedSubviews.count == previous.count
        else { return false }
        for (index, (old, new)) in zip(previous, items).enumerated() {
            let isLast = index == items.count - 1
            let tailMayChange = isLast || index == previous.count - 1
            if old == new, !tailMayChange,
               !new.contains(where: { mathHydrationChanged($0, images: images) }) { continue }
            guard let row = list.arrangedSubviews[index] as? UIStackView, row.arrangedSubviews.count == 2,
                  let children = row.arrangedSubviews[1] as? UIStackView,
                  updateChildren(children, from: old, to: new, images: images, tail: isLast ? tail : nil)
            else { return false }
        }
        for index in previous.count..<items.count {
            let tail = index == items.count - 1 ? tail : nil
            list.addArrangedSubview(listRow(start: start, index: index, item: items[index], images: images, tail: tail))
        }
        return true
    }

    /// 같은 언어·같은 수신 상태의 코드 블록이면 본문·복사 원문·색 범위 요청만 바꾼다. 수신 중에는 tick마다
    /// plain 본문만 바꾼다. 수신 상태가 바뀌었으면(펜스가 닫힘, 스트림이 끝남) 본문 종류가 달라지므로
    /// false — 호출자가 다이어그램·하이라이트 뷰로 새로 만든다.
    private func updateCodeBlock(_ view: UIView, language: String?, code: String, isReceiving: Bool) -> Bool {
        guard let container = view as? CodeBlockContainerView, container.isReceiving == isReceiving,
              container.arrangedSubviews.count == 2,
              let header = container.arrangedSubviews[0] as? UIStackView,
              let copy = header.arrangedSubviews.last as? RichMarkdownCopyButton
        else { return false }

        // 다이어그램 뷰는 WKWebView라 만들 때마다 콘텐츠 프로세스를 띄운다. 렌더러가 원문 갱신을 지원하면
        // 원문이 바뀌어도 새로 만들지 않는다 (2026-10-14 iPad Pro M5 실측: 6 스칼라 조각 스트리밍에서 25회 생성).
        if !isReceiving, let diagram = codeBlocks.diagramRenderer(for: language) {
            guard diagram.updateUIView(container.arrangedSubviews[1], source: code, theme: theme) else { return false }
            copy.payload = code
            return true
        }

        guard let scroll = container.arrangedSubviews[1] as? HorizontalScrollBlock,
              let body = scroll.content as? RichMarkdownTextView
        else { return false }

        copy.payload = code
        body.highlightTask = nil
        body.attributedText = NSAttributedString(string: code, attributes: [
            .font: codeUIFont,
            .foregroundColor: UIColor(theme.textColor),
        ])
        scroll.setContentSize(Self.fittingSize(body))
        if !isReceiving {
            applyHighlight(to: body, code: code, language: language)
        }
        return true
    }

    /// 열 수·정렬이 같은 표면 내용이 바뀐 셀만 다시 채우고 열 폭을 다시 잰다. 행이 늘어나면 기존 셀은
    /// 그대로 두고 새 행만 붙인다. 행이 줄거나 기존 행의 칸 수가 바뀌면 false로 표 하나를 새로 만든다.
    private func updateTable(
        _ view: UIView,
        from previous: ParsedTable,
        to table: ParsedTable,
        images: [MathSegment: RenderedMath]
    ) -> Bool {
        let rows = [table.header] + table.rows
        let previousRows = [previous.header] + previous.rows
        guard let block = view as? TableScrollBlock,
              let content = block.content as? UIStackView,
              previous.columnAlignments == table.columnAlignments,
              rows.count >= previousRows.count, block.cells.count == previousRows.count,
              zip(rows, previousRows).allSatisfy({ $0.count == $1.count }),
              zip(previousRows, block.cells).allSatisfy({ $0.count == $1.count })
        else { return false }

        for (rowIndex, cells) in rows.prefix(previousRows.count).enumerated() {
            for (column, runs) in cells.enumerated()
            where runs != previousRows[rowIndex][column] || mathHydrationChanged(runs, images: images) {
                let cell = block.cells[rowIndex][column]
                configure(
                    cell,
                    runs: rowIndex == 0 ? runs.map(\.boldened) : runs,
                    images: images,
                    font: bodyUIFont,
                    tail: nil
                )
                // `attributedText` 대입이 정렬을 natural로 되돌린다. 생성 경로처럼 구성 뒤에 다시 건다.
                cell.textAlignment = textAlignment(for: table.columnAlignments, at: column)
                block.cellSizes[rowIndex][column] = nil
            }
        }
        // 스트리밍은 행을 끝에만 더한다. 새 행의 셀만 만들어 붙인다.
        for rowIndex in previousRows.count..<rows.count {
            let row = tableRow(rows[rowIndex], at: rowIndex, alignments: table.columnAlignments, images: images)
            content.addArrangedSubview(row.view)
            block.appendRow(row.cells, widthConstraints: row.widthConstraints)
        }
        // 헤더가 바뀌면 본문 셀 힌트도 따라 바뀐다. 아니면 새 행에만 단다.
        applyTableAccessibilityHints(
            block,
            header: table.header,
            fromRow: table.header == previous.header ? previousRows.count : 0
        )
        layoutTableColumns(block)
        return true
    }

    /// 이전 rebuild 이후 raster 준비 여부가 바뀐 인라인 수식이 있는가. 내용이 같은 셀·자식도 이때는
    /// 원문 ↔ attachment를 바꿔 끼워야 한다.
    private func mathHydrationChanged(_ runs: [InlineRun], images: [MathSegment: RenderedMath]) -> Bool {
        runs.contains { run in
            guard case .math(let segment) = run.content else { return false }
            return (renderedImages[segment] == nil) != (images[segment] == nil)
        }
    }

    private func mathHydrationChanged(_ block: ParsedBlock, images: [MathSegment: RenderedMath]) -> Bool {
        switch block {
        case .paragraph(let runs), .heading(_, let runs):
            return mathHydrationChanged(runs, images: images)
        case .blockQuote(let children):
            return children.contains { mathHydrationChanged($0, images: images) }
        case .unorderedList(let items), .orderedList(_, let items):
            return items.joined().contains { mathHydrationChanged($0, images: images) }
        case .table(let table):
            return (table.header + table.rows.flatMap { $0 }).contains { mathHydrationChanged($0, images: images) }
        case .blockMath, .codeBlock, .thematicBreak:
            // 블록 수식은 벡터 뷰라 이미지 사전을 쓰지 않는다.
            return false
        }
    }

    /// 목표 배열로 `blockStack`을 맞춘다.
    ///
    /// 재사용 prefix가 이미 같은 순서로 실려 있으면 뒤쪽만 교체한다. fallback 뷰가
    /// 실려 있는 등 prefix가 계층과 다르면 전량 재배치하되 뷰 인스턴스는 유지한다.
    /// `addArrangedSubview`는 계층에서 떼어낸 뷰에만 호출한다 — 이미 arranged인 뷰에
    /// 다시 호출하면 순서가 바뀔 수 있다. 계층을 바꿨으면 true.
    @discardableResult
    private func setBlockViews(_ views: [UIView], reusedCount: Int) -> Bool {
        let attached = blockStack.arrangedSubviews
        let prefixIsAttached = attached.count >= reusedCount
            && zip(attached, views).prefix(reusedCount).allSatisfy { $0 === $1 }
        let keptCount = prefixIsAttached ? reusedCount : 0
        let removed = attached.dropFirst(keptCount)
        let added = views.dropFirst(keptCount)

        for view in removed {
            blockStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for view in added {
            blockStack.addArrangedSubview(view)
        }
        return !removed.isEmpty || !added.isEmpty
    }

    private var currentAppearance: AppearanceKey {
        AppearanceKey(
            theme: theme,
            bodyFont: bodyUIFont,
            codeFont: codeUIFont,
            textColorRGBA: UIColor(theme.textColor).resolvedColor(with: traitCollection).rgbaValue,
            displayScale: displayScale,
            codeBlocks: codeBlocks
        )
    }

    /// 이 블록이 수식 이미지 사전에서 실제로 찾아 쓰는 수식 중 준비된 개수.
    private func mathImageCount(_ block: ParsedBlock, images: [MathSegment: RenderedMath]) -> Int {
        switch block {
        case .paragraph(let runs), .heading(_, let runs):
            return runs.reduce(0) { count, run in
                guard case .math(let segment) = run.content, images[segment] != nil else { return count }
                return count + 1
            }
        case .blockMath:
            // 블록 수식은 벡터 뷰로 그려 이미지 사전을 쓰지 않는다. 값이 같으면
            // hydration 게시에서도 무조건 재사용이다.
            return 0
        case .blockQuote(let children):
            return children.reduce(0) { $0 + mathImageCount($1, images: images) }
        case .unorderedList(let items), .orderedList(_, let items):
            return items.joined().reduce(0) { $0 + mathImageCount($1, images: images) }
        case .table(let table):
            return (table.header + table.rows.flatMap { $0 }).reduce(0) { count, runs in
                count + runs.reduce(0) { runCount, run in
                    guard case .math(let segment) = run.content, images[segment] != nil else {
                        return runCount
                    }
                    return runCount + 1
                }
            }
        case .codeBlock, .thematicBreak:
            return 0
        }
    }

    private func scheduleContentSizeChange() {
        guard !contentSizeChangeScheduled else { return }
        contentSizeChangeScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.contentSizeChangeScheduled = false
            self.onContentSizeChange?()
        }
    }

    // MARK: - Blocks

    private func blockView(
        _ block: ParsedBlock,
        images: [MathSegment: RenderedMath],
        tail: RichMarkdownStreamingOptions? = nil
    ) -> UIView {
        switch block {
        case .paragraph(let runs):
            return runsTextView(runs, images: images, font: bodyUIFont, tail: tail)

        case .heading(let level, let runs):
            let view = runsTextView(
                runs,
                images: images,
                font: theme.headingFont(level: level).resolvedUIFont(compatibleWith: traitCollection),
                tail: tail
            )
            view.accessibilityTraits.insert(.header)
            return view

        case .codeBlock(let language, let code, let fence):
            return codeBlockView(
                language: language,
                code: code,
                isReceiving: fence.isReceiving(hasStreamingTail: tail != nil)
            )

        case .blockMath(let segment):
            return blockMathView(segment: segment)

        case .blockQuote(let children):
            let bar = UIView()
            bar.backgroundColor = UIColor(theme.quoteBar)
            bar.layer.cornerRadius = 2
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.widthAnchor.constraint(equalToConstant: 4).isActive = true

            let row = UIStackView(arrangedSubviews: [
                bar,
                verticalStack(spacing: 8, children.enumerated().map { index, child in
                    blockView(child, images: images, tail: index == children.count - 1 ? tail : nil)
                }),
            ])
            row.axis = .horizontal
            row.spacing = 8
            row.alignment = .fill
            return row

        case .unorderedList(let items):
            return verticalStack(spacing: 4, items.enumerated().map { index, item in
                listRow(start: nil, index: index, item: item, images: images, tail: index == items.count - 1 ? tail : nil)
            })

        case .orderedList(let start, let items):
            return verticalStack(spacing: 4, items.enumerated().map { index, item in
                listRow(start: start, index: index, item: item, images: images, tail: index == items.count - 1 ? tail : nil)
            })

        case .table(let table):
            return tableView(table, images: images)

        case .thematicBreak:
            let line = UIView()
            line.backgroundColor = .separator
            line.translatesAutoresizingMaskIntoConstraints = false
            line.heightAnchor.constraint(equalToConstant: 1 / displayScale).isActive = true
            return line
        }
    }

    /// 목록 한 항목. 순서 목록(`start`가 있음)은 `start + index`번, 아니면 글머리표다. 생성과 스트리밍
    /// 항목 추가가 함께 쓴다.
    private func listRow(
        start: Int?,
        index: Int,
        item: [ParsedBlock],
        images: [MathSegment: RenderedMath],
        tail: RichMarkdownStreamingOptions? = nil
    ) -> UIView {
        let label = UILabel()
        label.text = start.map { "\($0 + index)." } ?? "•"
        label.textColor = UIColor(theme.textColor)
        label.font = start == nil ? bodyUIFont : bodyUIFont.monospacedDigitVariant
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = UIStackView(arrangedSubviews: [
            label,
            verticalStack(spacing: 4, item.enumerated().map { index, child in
                blockView(child, images: images, tail: index == item.count - 1 ? tail : nil)
            }),
        ])
        row.axis = .horizontal
        row.spacing = 8
        // ponytail: 중첩 스택은 firstBaseline이 불안정하다. top 정렬로 고정한다.
        row.alignment = .top
        return row
    }

    private func tableView(_ table: ParsedTable, images: [MathSegment: RenderedMath]) -> UIView {
        let rows = ([table.header] + table.rows).enumerated().map { rowIndex, cells in
            tableRow(cells, at: rowIndex, alignments: table.columnAlignments, images: images)
        }
        let block = TableScrollBlock(
            content: verticalStack(spacing: 0, rows.map(\.view)),
            contentSize: CGSize(width: 96, height: 1)
        )
        for row in rows {
            block.appendRow(row.cells, widthConstraints: row.widthConstraints)
        }
        block.accessibilityContainerType = .semanticGroup
        applyTableAccessibilityHints(block, header: table.header)
        layoutTableColumns(block)
        return block
    }

    /// 표 한 행의 셀·폭 제약·행 스택. 생성과 스트리밍 행 추가가 함께 써서 헤더 굵게·배경·테두리·정렬이 같다.
    private func tableRow(
        _ cells: [[InlineRun]],
        at rowIndex: Int,
        alignments: [ParsedTable.ColumnAlignment?],
        images: [MathSegment: RenderedMath]
    ) -> (view: UIStackView, cells: [RichMarkdownTextView], widthConstraints: [NSLayoutConstraint]) {
        let borderColor = UIColor(theme.textColor)
            .resolvedColor(with: traitCollection)
            .withAlphaComponent(0.2)
            .cgColor
        let cellViews = cells.enumerated().map { column, runs in
            let cell = runsTextView(
                rowIndex == 0 ? runs.map(\.boldened) : runs,
                images: images,
                font: bodyUIFont,
                inset: UIEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
            )
            cell.textAlignment = textAlignment(for: alignments, at: column)
            cell.backgroundColor = rowIndex == 0 ? UIColor(theme.codeHeaderBackground) : .clear
            cell.layer.borderColor = borderColor
            cell.layer.borderWidth = 0.5
            if rowIndex == 0 { cell.accessibilityTraits.insert(.header) }
            return cell
        }
        // 폭 상수는 `layoutTableColumns`가 정한다. 자리만 잡아 두고 스트리밍 갱신에서 상수를 바꾼다.
        let widthConstraints = cellViews.map { cell in
            let constraint = cell.widthAnchor.constraint(equalToConstant: 96)
            constraint.isActive = true
            return constraint
        }
        let row = UIStackView(arrangedSubviews: cellViews)
        row.axis = .horizontal
        row.spacing = 0
        row.alignment = .fill
        return (row, cellViews, widthConstraints)
    }

    /// 헤더 텍스트를 담은 행·열 힌트를 `firstRow` 행부터 단다. 스트리밍 행 추가는 새 행만, 헤더가 바뀌면
    /// 본문 셀 힌트도 따라 바뀌므로 전부 다시 단다.
    private func applyTableAccessibilityHints(
        _ block: TableScrollBlock,
        header: [[InlineRun]],
        fromRow firstRow: Int = 0
    ) {
        guard firstRow < block.cells.count else { return }
        let headers = header.map {
            spokenText($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for (rowIndex, cells) in block.cells.enumerated().dropFirst(firstRow) {
            for (column, cell) in cells.enumerated() {
                if rowIndex == 0 {
                    cell.accessibilityHint = "열 \(column + 1), 헤더"
                } else {
                    let header = headers.indices.contains(column) ? headers[column] : ""
                    cell.accessibilityHint = "행 \(rowIndex), 열 \(column + 1), 헤더 \(header)"
                }
            }
        }
    }

    /// 열 폭(셀 자연 폭의 최대, 96…240pt)과 표 전체 크기를 셀 크기에서 정한다. 생성과 스트리밍
    /// in-place 갱신이 같은 규칙을 쓴다. 셀 크기는 `cellSizes`에 두고 새로 만들었거나 다시 채운 셀만
    /// 잰다 — 그대로인 셀까지 tick마다 두 번씩 재면 표가 길수록 tick이 느려진다.
    private func layoutTableColumns(_ block: TableScrollBlock) {
        let sizes = block.cells.indices.map { row in
            block.cells[row].indices.map { cachedCellSize(block, row: row, column: $0) }
        }
        let columnCount = block.cells.first?.count ?? 0
        let columnWidths = (0..<columnCount).map { column in
            let naturalWidth = sizes.compactMap { row in
                row.indices.contains(column) ? row[column].natural.width : nil
            }.max() ?? 96
            return min(max(naturalWidth, 96), 240)
        }
        for row in block.widthConstraints {
            for (column, constraint) in row.enumerated()
            where columnWidths.indices.contains(column) && constraint.constant != columnWidths[column] {
                constraint.constant = columnWidths[column]
            }
        }
        let contentWidth = columnWidths.reduce(0, +)
        // content의 고정 높이를 다시 fit하면 초기 1pt 또는 이전 높이에 갇힌다.
        // 확정 열 폭에서 셀 높이를 구하고 각 행의 최대 높이를 합산한다.
        let contentHeight = block.cells.indices.reduce(CGFloat.zero) { height, row in
            let rowHeight = zip(block.cells[row].indices, columnWidths)
                .map { cellHeight(block, row: row, column: $0, width: $1) }
                .max() ?? 0
            return height + rowHeight
        }
        block.setContentSize(CGSize(width: ceil(contentWidth), height: max(1, ceil(contentHeight))))
    }

    /// 캐시된 셀 크기. 비어 있으면(새로 만들었거나 다시 채운 셀) 자연 크기를 재서 채운다.
    private func cachedCellSize(_ block: TableScrollBlock, row: Int, column: Int) -> TableScrollBlock.CellSize {
        if let size = block.cellSizes[row][column] { return size }
        let size = TableScrollBlock.CellSize(natural: Self.fittingSize(block.cells[row][column]))
        block.cellSizes[row][column] = size
        return size
    }

    /// 열 폭에서의 셀 높이. 자연 폭이 열 폭 안에 들면 줄바꿈이 없어 자연 높이와 같다. 240pt 상한에 눌려
    /// 줄바꿈되는 셀만 그 폭에서 한 번 더 재고, 내용과 폭이 그대로인 동안은 그 값을 쓴다.
    private func cellHeight(_ block: TableScrollBlock, row: Int, column: Int, width: CGFloat) -> CGFloat {
        let size = cachedCellSize(block, row: row, column: column)
        if width >= size.natural.width { return size.natural.height }
        if let wrapped = size.wrapped, wrapped.width == width { return wrapped.height }
        let height = Self.fittingSize(block.cells[row][column], width: width).height
        block.cellSizes[row][column]?.wrapped = (width, height)
        return height
    }

    private func textAlignment(
        for alignments: [ParsedTable.ColumnAlignment?],
        at column: Int
    ) -> NSTextAlignment {
        guard alignments.indices.contains(column) else { return .left }
        switch alignments[column] {
        case .center: return .center
        case .right: return .right
        case .left, .none: return .left
        }
    }

    /// 코드 블록(헤더 + 본문). 수신 중이면 다이어그램·하이라이트 없이 plain 본문이다
    /// (`ParsedCodeFence.isReceiving`).
    private func codeBlockView(language: String?, code: String, isReceiving: Bool) -> UIView {
        let title = UILabel()
        title.text = language ?? "code"
        title.font = theme.codeLabelFont.resolvedUIFont(compatibleWith: traitCollection)
        // secondaryLabel(회색)은 밝은 헤더 배경에서 작은 텍스트 대비 기준(4.5:1)에
        // 미달해 접근성 audit이 실패한다. 테마 텍스트 색을 쓴다.
        title.textColor = UIColor(theme.textColor)
        title.setContentHuggingPriority(.required, for: .horizontal)

        let copy = copyButton(text: code, accessibilityLabel: "코드 복사")

        let header = UIStackView(arrangedSubviews: [title, UIView(), copy])
        header.axis = .horizontal
        header.spacing = 4
        header.alignment = .center
        header.isLayoutMarginsRelativeArrangement = true
        header.layoutMargins = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        header.backgroundColor = UIColor(theme.codeHeaderBackground)

        let container = CodeBlockContainerView(isReceiving: isReceiving)
        container.addArrangedSubview(header)
        container.addArrangedSubview(codeBlockBody(language: language, code: code, isReceiving: isReceiving))
        container.axis = .vertical
        container.alignment = .fill
        container.layer.cornerRadius = 8
        container.clipsToBounds = true
        return container
    }

    /// 코드 블록 본문. 담당 다이어그램 렌더러가 있으면 그 뷰로 대체하고, 없으면
    /// 지금까지와 같은 가로 스크롤 monospace 텍스트다. 헤더(언어 라벨·복사)는 양쪽 공통이다.
    /// 수신 중이면 다이어그램 렌더러와 하이라이터를 쓰지 않는다.
    private func codeBlockBody(language: String?, code: String, isReceiving: Bool) -> UIView {
        if !isReceiving, let diagram = codeBlocks.diagramRenderer(for: language) {
            let view = diagram.makeUIView(source: code, theme: theme) { [weak self] in
                guard let self else { return }
                // 다이어그램 높이는 렌더가 끝나야 정해진다. 셀 self-sizing을 다시 돌린다.
                self.invalidateIntrinsicContentSize()
                self.scheduleContentSizeChange()
            }
            view.backgroundColor = UIColor(theme.codeBlockBackground)
            return view
        }

        let body = Self.textView(
            NSAttributedString(string: code, attributes: [
                .font: codeUIFont,
                .foregroundColor: UIColor(theme.textColor),
            ]),
            inset: UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        )

        let scroll = HorizontalScrollBlock(content: body, contentSize: Self.fittingSize(body))
        scroll.backgroundColor = UIColor(theme.codeBlockBackground)
        if !isReceiving {
            applyHighlight(to: body, code: code, language: language)
        }
        return scroll
    }

    /// 색 범위가 도착하면 같은 글자·같은 폰트 위에 색만 덮는다.
    ///
    /// 레이아웃 크기는 이 시점에 이미 확정돼 있고 색만 바뀌므로 `horizontalScroll`의 고정
    /// 크기 제약을 다시 계산할 필요가 없다 — 코드 블록이 늘었다 줄었다 하지 않는다.
    private func applyHighlight(to view: RichMarkdownTextView, code: String, language: String?) {
        guard let highlighter = codeBlocks.highlighter, let language, !code.isEmpty else { return }
        let colors = theme.syntax
        let font = codeUIFont
        let textColor = UIColor(theme.textColor)
        view.highlightTask = Task { @MainActor [weak view] in
            let spans = await highlighter.spans(for: code, language: language)
            // 미지원 언어·실패는 빈 배열이다. 그대로 plain을 유지한다.
            // 뷰가 재사용으로 다른 코드를 담고 있으면 늦게 온 색을 적용하지 않는다.
            guard !Task.isCancelled, !spans.isEmpty,
                  let view, view.attributedText.string == code
            else { return }
            view.attributedText = RichMarkdownHighlightSegments.attributed(
                code: code,
                spans: spans,
                colors: colors,
                font: font,
                textColor: textColor
            )
        }
    }

    /// 블록 수식은 raster가 아니라 RaTeX native 벡터 뷰로 그린다.
    ///
    /// RaTeX native 뷰는 동기 measure 후 CoreText로 직접 드로잉하므로
    /// 이미지 중간 단계가 없다. 그래서 크기가 이 시점에 확정되고, 이미지 도착을 기다리는
    /// 원문 → 이미지 교체와 그에 따른 셀 리사이즈가 사라진다.
    /// 인라인 수식은 `NSTextAttachment`가 이미지를 요구하므로 raster를 유지한다.
    private func blockMathView(segment: MathSegment) -> UIView {
        let content: UIView
        let contentSize: CGSize
        if let vector = vectorMathView(for: segment) {
            content = vector
            contentSize = vector.intrinsicContentSize
        } else {
            // preflight 초과·latex parse 실패 시 원래 구분자를 포함한 source를 표시한다.
            let view = Self.textView(NSAttributedString(string: segment.source, attributes: [
                .font: codeUIFont,
                .foregroundColor: UIColor(theme.textColor),
            ]))
            content = view
            contentSize = Self.fittingSize(view)
        }

        let copy = copyButton(text: segment.source, accessibilityLabel: "수식 원문 복사")
        let row = UIStackView(arrangedSubviews: [
            HorizontalScrollBlock(
                content: content,
                contentSize: contentSize,
                alignment: theme.equationAlignment
            ),
            copy,
        ])
        row.axis = .horizontal
        row.spacing = 8
        row.alignment = .top
        return row
    }

    /// 블록 수식의 벡터 뷰. 실패(preflight 초과·latex parse 오류)는 nil이다.
    ///
    /// 요청 재료는 raster와 동일한 `MathRenderKey`다 — 같은 preflight 상한을 지나고
    /// 인라인 수식과 폰트·색·mode 해석이 갈리지 않는다.
    private func vectorMathView(for segment: MathSegment) -> UIView? {
        let textColor = UIColor(theme.textColor).resolvedColor(with: traitCollection)
        let key = MathRenderKey(
            latex: segment.latex,
            pointSize: bodyUIFont.pointSize,
            colorRGBA: textColor.rgbaValue,
            isDisplay: segment.kind.isDisplay,
            displayScale: displayScale
        )
        guard let view = BlockMathVectorView.make(key: key, textColor: textColor) else { return nil }

        // 벡터 드로잉은 텍스트로 읽히지 않는다. raster `UIImageView`와 같은 표현을 준다.
        view.isAccessibilityElement = true
        view.accessibilityLabel = "수식: \(segment.latex)"
        return view
    }

    // MARK: - Inline runs

    private func runsTextView(
        _ runs: [InlineRun],
        images: [MathSegment: RenderedMath],
        font: UIFont,
        tail: RichMarkdownStreamingOptions? = nil,
        inset: UIEdgeInsets = .zero
    ) -> RichMarkdownTextView {
        let view = Self.textView(NSAttributedString(), inset: inset)
        configure(view, runs: runs, images: images, font: font, tail: tail)
        return view
    }

    /// 생성·in-place 갱신이 함께 쓰는 텍스트 블록 구성. tail이면 미닫힌 opener를 숨기고 꼬리를 페이드한다.
    private func configure(
        _ view: RichMarkdownTextView,
        runs: [InlineRun],
        images: [MathSegment: RenderedMath],
        font: UIFont,
        tail: RichMarkdownStreamingOptions?
    ) {
        let displayRuns = tail?.hidesUnclosedInlineMarks == true
            ? StreamingTail.hidingUnclosedOpeners(runs, dollarMath: dollarMath.core)
            : runs
        let plan = StreamingTail.fadePlan(displayRuns, graphemeCount: tail?.tailFadeGraphemeCount ?? 0)

        let string = NSMutableAttributedString()
        for run in plan.head {
            string.append(attributed(run, images: images, font: font))
        }
        for piece in plan.tail {
            var run = piece.run
            run.content = .text(piece.text)
            string.append(attributed(run, images: images, font: font, alpha: CGFloat(piece.alpha)))
        }
        view.attributedText = string
        // 스트리밍 문단은 코드 없이 시작해 나중에 백틱이 닫힐 수 있다. 장식은 처음 필요할 때 설치한다.
        if view.inlineCodeDecoration == nil, Self.contains(.inlineCodeChip, in: string) {
            view.inlineCodeDecoration = InlineCodeDecorationView.install(on: view)
        }
        if view.linkBadgeDecoration == nil, Self.contains(.linkBadge, in: string) {
            view.linkBadgeDecoration = InlineCodeDecorationView.installLinkBadges(on: view)
        }

        // 수식이 든 문단의 접근성 표현: "수식: 원본 LaTeX"를 읽기 순서대로 제공한다.
        // 링크가 있는 문단은 덮어쓰지 않는다 — 개별 link semantics를 없애지 않기 위함 (§5).
        // 숨긴 마크를 읽지 않도록 표시 run을 쓴다.
        var hasMath = false
        var hasLink = false
        for run in displayRuns {
            switch run.content {
            case .math: hasMath = true
            case .link: hasLink = true
            default: break
            }
        }
        view.spokenOverride = hasMath && !hasLink ? spokenText(displayRuns) : nil
        view.invalidateIntrinsicContentSize()
    }

    private func attributed(
        _ run: InlineRun,
        images: [MathSegment: RenderedMath],
        font: UIFont,
        alpha: CGFloat = 1
    ) -> NSAttributedString {
        switch run.content {
        case .text(let string):
            return NSAttributedString(
                string: string,
                attributes: baseAttributes(run, font: font, alpha: alpha)
            )

        case .code(let code):
            var attributes = baseAttributes(run, font: codeUIFont)
            // 칩(둥근 배경+테두리)은 사각형만 그리는 `.backgroundColor` 대신
            // `InlineCodeDecorationView`가 이 attribute를 읽어 그린다.
            attributes[.foregroundColor] = UIColor(theme.inlineCodeForeground)
            attributes[.inlineCodeChip] = InlineCodeChipStyle(theme: theme)
            return NSAttributedString(string: code, attributes: attributes)

        case .math(let segment):
            guard let rendered = images[segment] else {
                return NSAttributedString(string: segment.source, attributes: baseAttributes(run, font: font))
            }
            let attachment = MathTextAttachment(image: rendered.image, descent: rendered.descent)
            return NSAttributedString(attachment: attachment)

        case .link(let label, let destination):
            var attributes = baseAttributes(run, font: font)
            attributes[.link] = destination
            if let badge = theme.linkBadge, badge.matches(destination) {
                // 배지 배경은 `InlineCodeDecorationView.installLinkBadges`가 그린다. 배경이 구분 수단이라 밑줄은 없다.
                attributes[.font] = badge.font.resolvedUIFont(compatibleWith: traitCollection)
                attributes[.foregroundColor] = UIColor(badge.foreground)
                attributes[.linkBadge] = InlineCodeChipStyle(linkBadge: badge)
                return NSAttributedString(string: RichMarkdownLinkBadge.paddedLabel(label), attributes: attributes)
            }
            // 대비 기준을 넘는 링크 색 + 밑줄(색 외 구분 수단).
            attributes[.foregroundColor] = UIColor(theme.linkColor)
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            return NSAttributedString(string: label, attributes: attributes)

        case .hardBreak:
            return NSAttributedString(string: "\n", attributes: baseAttributes(run, font: font))

        case .softBreak:
            return NSAttributedString(string: " ", attributes: baseAttributes(run, font: font))
        }
    }

    private func baseAttributes(
        _ run: InlineRun,
        font: UIFont,
        alpha: CGFloat = 1
    ) -> [NSAttributedString.Key: Any] {
        let textColor = UIColor(theme.textColor)
        var attributes: [NSAttributedString.Key: Any] = [
            .font: Self.styled(font, bold: run.bold, italic: run.italic),
            // 동적 색을 유지한 채 alpha만 낮춘다. 트레잇 변화는 AppearanceKey가 rebuild로 잡는다.
            .foregroundColor: alpha < 1 ? textColor.withAlphaComponent(alpha) : textColor,
        ]
        if run.strikethrough {
            attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        return attributes
    }

    private func spokenText(_ runs: [InlineRun]) -> String {
        runs.map { run in
            switch run.content {
            case .text(let string): return string
            case .code(let code): return code
            case .math(let segment): return "수식: \(segment.latex)"
            case .link(let label, _): return label
            case .hardBreak, .softBreak: return " "
            }
        }.joined()
    }

    // MARK: - View factories

    /// 구성(스크롤·inset·padding)을 끝낸 뒤 내용을 넣는다. 내용을 먼저 넣으면 스크롤 가능한 기본
    /// 상태에서 contentSize용 TextKit 레이아웃이 돌고, 이어지는 구성 변경이 그 레이아웃을 버린다
    /// (iPad 8 실측: setAttributedText 경로 12%, 2026-10-15 시뮬레이터: 150개 생성 785 → 331 ms).
    /// internal visibility는 `@testable` 크기 동등성 테스트에도 사용한다.
    static func textView(_ attributed: NSAttributedString, inset: UIEdgeInsets = .zero) -> RichMarkdownTextView {
        let view = RichMarkdownTextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = inset
        view.textContainer.lineFragmentPadding = 0
        // 링크 색·밑줄은 attributed string이 정한다.
        view.linkTextAttributes = [:]
        // 폰트는 rebuild가 다시 만든다. UIKit의 자동 스케일링은 쓰지 않는다.
        view.adjustsFontForContentSizeCategory = false
        view.attributedText = attributed
        if Self.contains(.inlineCodeChip, in: attributed) {
            view.inlineCodeDecoration = InlineCodeDecorationView.install(on: view)
        }
        if Self.contains(.linkBadge, in: attributed) {
            view.linkBadgeDecoration = InlineCodeDecorationView.installLinkBadges(on: view)
        }
        return view
    }

    private static func contains(_ key: NSAttributedString.Key, in attributed: NSAttributedString) -> Bool {
        var found = false
        attributed.enumerateAttribute(
            key,
            in: NSRange(location: 0, length: attributed.length)
        ) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    private func copyButton(text: String, accessibilityLabel: String) -> UIButton {
        let button = RichMarkdownCopyButton(type: .system)
        button.payload = text
        button.setImage(UIImage(systemName: "doc.on.doc"), for: .normal)
        // SwiftUI 렌더러(`CopyButton`)의 `.imageScale(.small)`과 같은 글리프 크기.
        // 없으면 기본 심볼 크기라 UIKit 쪽 아이콘이 더 크게 보인다.
        // 히트 타깃은 아래 44×44 제약이 담당하므로 글리프만 줄어든다.
        button.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(textStyle: .body, scale: .small),
            forImageIn: .normal
        )
        // UIButton(type: .system)의 기본 tint는 시스템 파랑이다. SwiftUI 렌더러와
        // 같은 색 규칙을 쓰고 테마로 제어할 수 있게 textColor로 고정한다.
        button.tintColor = UIColor(theme.textColor)
        button.accessibilityLabel = accessibilityLabel
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setContentHuggingPriority(.required, for: .horizontal)
        // 최소 44×44pt hit target (§5 접근성). 고정 크기다: 아이콘 교체로 폭이 바뀌면
        // 가로 ScrollView가 재측정되고 XCUITest의 idle 대기가 풀리지 않는다.
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44),
        ])
        button.addAction(
            UIAction { [weak button] _ in
                guard let button else { return }
                // 생성 시점의 원문을 캡처하지 않는다 — 스트리밍 in-place 갱신은 `payload`만 바꾼다.
                CopyButton.copy(button.payload)
                // ponytail: 체크 표시는 다시 누를 때까지 유지한다 (SwiftUI판과 동일 규칙).
                button.setImage(UIImage(systemName: "checkmark"), for: .normal)
            },
            for: .primaryActionTriggered
        )
        return button
    }

    private func verticalStack(spacing: CGFloat, _ views: [UIView]) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: views)
        stack.axis = .vertical
        stack.spacing = spacing
        stack.alignment = .fill
        return stack
    }

    // MARK: - Fonts

    /// 굵게/기울임 적용.
    ///
    /// 한글은 시스템 폰트에 italic 변형이 없어 기울임이 시각적으로 적용되지 않는다
    /// (iOS 제약). italic 요청이 실패할 때 bold까지 잃지 않도록 bold만 재시도한다.
    private static func styled(_ font: UIFont, bold: Bool, italic: Bool) -> UIFont {
        guard bold || italic else { return font }
        var traits = font.fontDescriptor.symbolicTraits
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        if let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
            return UIFont(descriptor: descriptor, size: font.pointSize)
        }
        if bold,
           let descriptor = font.fontDescriptor.withSymbolicTraits(
               font.fontDescriptor.symbolicTraits.union(.traitBold)
           ) {
            return UIFont(descriptor: descriptor, size: font.pointSize)
        }
        return font
    }

    /// 줄바꿈을 유지한 자연 크기. 가로 스크롤 콘텐츠 폭을 정하는 데 쓴다.
    private static func fittingSize(
        _ view: UITextView,
        width: CGFloat = CGFloat.greatestFiniteMagnitude
    ) -> CGSize {
        let size = view.sizeThatFits(
            CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        )
        return CGSize(width: ceil(size.width), height: ceil(size.height))
    }
}

/// 인라인 수식 attachment.
///
/// `bounds` 프로퍼티에 넣은 값은 `UITextView`에 실린 뒤 `.zero`로 읽히고 baseline 보정이
/// 사라진다(실측). 그래서 TextKit이 레이아웃 때 실제로 묻는
/// `attachmentBounds(for:proposedLineFragment:glyphPosition:characterIndex:)`를 직접 답한다.
final class MathTextAttachment: NSTextAttachment {
    let descent: CGFloat

    init(image: UIImage, descent: CGFloat) {
        self.descent = descent
        super.init(data: nil, ofType: nil)
        self.image = image
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("MathTextAttachment는 코드로만 생성한다")
    }

    override func attachmentBounds(
        for textContainer: NSTextContainer?,
        proposedLineFragment lineFrag: CGRect,
        glyphPosition position: CGPoint,
        characterIndex charIndex: Int
    ) -> CGRect {
        guard let size = image?.size else { return .zero }
        // origin.y는 baseline 기준 오프셋이다. `-descent`로 내려
        // SwiftUI판의 `baselineOffset(-descent)`와 같은 정렬을 만든다 (§5).
        return CGRect(x: 0, y: -descent, width: size.width, height: size.height)
    }
}

/// 수식 이미지는 text attachment라 본문 텍스트로 읽히지 않는다.
/// 합성 label을 지정한 경우 UITextView 기본 value(본문)와 이중 낭독되지 않도록 value를 비운다.
final class RichMarkdownTextView: UITextView {
    var spokenOverride: String? {
        didSet { accessibilityLabel = spokenOverride }
    }

    var inlineCodeDecoration: InlineCodeDecorationView?
    var linkBadgeDecoration: InlineCodeDecorationView?

    /// 이 뷰의 코드 블록 색 범위를 기다리는 작업. 스트리밍은 tick마다 tail 블록 뷰를 새로
    /// 만들므로, 버려진 뷰의 토큰화가 하이라이터 큐에 쌓이지 않게 여기서 취소한다.
    var highlightTask: Task<Void, Never>? {
        didSet { oldValue?.cancel() }
    }

    deinit { highlightTask?.cancel() }

    override var accessibilityValue: String? {
        get { spokenOverride == nil ? super.accessibilityValue : nil }
        set { super.accessibilityValue = newValue }
    }

    override var attributedText: NSAttributedString! {
        get { super.attributedText }
        set {
            super.attributedText = newValue
            inlineCodeDecoration?.invalidate()
            linkBadgeDecoration?.invalidate()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        inlineCodeDecoration?.refresh()
        linkBadgeDecoration?.refresh()
    }
}

/// 코드 블록 컨테이너(헤더 + 본문). 만들 때의 수신 상태를 기록한다.
///
/// 중첩 블록(인용·목록 안의 코드 블록)은 이전 tail을 따로 보관하지 않는다. 펜스가 닫히거나 스트림이
/// 끝나 수신 상태가 바뀌었는지는 이 값과 새 판정을 비교해 알고, 바뀌었으면 plain 본문을 그대로 두지 않는다.
final class CodeBlockContainerView: UIStackView {
    /// 수신 중(열린 펜스 + 스트리밍 tail)에 만든 plain 본문인가.
    let isReceiving: Bool

    init(isReceiving: Bool) {
        self.isReceiving = isReceiving
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("CodeBlockContainerView는 코드로만 생성한다")
    }
}

/// 복사 버튼. 스트리밍 in-place 갱신이 복사할 원문(`payload`)만 바꿀 수 있게 버튼이 값을 보관한다.
final class RichMarkdownCopyButton: UIButton {
    var payload = ""
}

/// 가로 스크롤 컨테이너. content 크기를 명시 제약으로 고정해 UIScrollView의 높이 모호성을 없앤다.
///
/// 스트리밍 in-place 갱신(코드 본문이 길어지는 tick)이 뷰를 다시 만들지 않고 크기 제약의 상수만
/// 바꿀 수 있게 제약을 보관한다.
class HorizontalScrollBlock: UIScrollView {
    let content: UIView
    /// container 최소 폭(≥)·content 폭은 width, container·content·scroll 높이는 height 속성이다.
    /// `setContentSize`는 속성으로 상수를 고르므로 순서에 의존하지 않는다.
    private var sizeConstraints: [NSLayoutConstraint] = []

    init(content: UIView, contentSize: CGSize, alignment: LatexEquationAlignment = .leading) {
        self.content = content
        super.init(frame: .zero)
        showsHorizontalScrollIndicator = false
        translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        // 정렬은 콘텐츠가 뷰포트보다 좁을 때만 의미가 있다. 컨테이너가 뷰포트 폭을
        // 채우고(우선순위 high), 콘텐츠가 더 넓으면 required >= 제약이 이겨 스크롤한다.
        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        addSubview(container)

        let fillsViewport = container.widthAnchor.constraint(equalTo: frameLayoutGuide.widthAnchor)
        fillsViewport.priority = .defaultHigh
        sizeConstraints = [
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: contentSize.width),
            container.heightAnchor.constraint(equalToConstant: contentSize.height),
            content.widthAnchor.constraint(equalToConstant: contentSize.width),
            content.heightAnchor.constraint(equalToConstant: contentSize.height),
            heightAnchor.constraint(equalToConstant: contentSize.height),
        ]
        NSLayoutConstraint.activate(sizeConstraints + [
            container.leadingAnchor.constraint(equalTo: contentLayoutGuide.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor),
            container.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor),
            container.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor),
            fillsViewport,
            content.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        switch alignment {
        case .leading:
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor).isActive = true
        case .center:
            content.centerXAnchor.constraint(equalTo: container.centerXAnchor).isActive = true
        case .trailing:
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor).isActive = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("HorizontalScrollBlock은 코드로만 생성한다")
    }

    /// 콘텐츠 자연 크기가 바뀌었을 때 제약 상수만 갱신한다. 뷰 계층은 그대로다.
    func setContentSize(_ size: CGSize) {
        for constraint in sizeConstraints {
            let constant = constraint.firstAttribute == .width ? size.width : size.height
            // 스트리밍 tick은 크기가 그대로인 경우가 많다. 바뀐 상수만 건다.
            if constraint.constant != constant { constraint.constant = constant }
        }
    }
}

/// 표 블록. 셀 텍스트 뷰와 폭 제약을 보관해 스트리밍 tick에서 표 전체를 다시 만들지 않는다.
final class TableScrollBlock: HorizontalScrollBlock {
    /// 셀 측정값. `natural`은 폭 제한 없는 크기, `wrapped`는 자연 폭보다 좁은 열 폭에서 잰 높이다.
    struct CellSize {
        let natural: CGSize
        var wrapped: (width: CGFloat, height: CGFloat)?
    }

    private(set) var cells: [[RichMarkdownTextView]] = []
    private(set) var widthConstraints: [[NSLayoutConstraint]] = []
    /// `cells`와 같은 모양의 측정 캐시. 다시 채운 셀은 nil로 비워 다음 열 배치에서만 다시 잰다.
    var cellSizes: [[CellSize?]] = []

    func appendRow(_ rowCells: [RichMarkdownTextView], widthConstraints rowConstraints: [NSLayoutConstraint]) {
        cells.append(rowCells)
        widthConstraints.append(rowConstraints)
        cellSizes.append(Array(repeating: nil, count: rowCells.count))
    }
}
