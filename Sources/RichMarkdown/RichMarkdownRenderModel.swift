import SwiftUI
import RichMarkdownCore

/// 비동기 렌더 계약 (DEVELOPMENT.md §4).
///
/// MainActor에서는 generation 관리와 게시만 한다. CPU parse/raster는 worker에서 실행한다.
/// 게시는 2단계: (1) 수식을 원문으로 둔 ParsedDocument, (2) 수식 이미지 hydration.
/// 스트리밍 append의 게시는 결과가 준비된 다음 디스플레이 프레임 첫머리에 반영한다.
@MainActor
package final class RichMarkdownRenderModel: ObservableObject {
    /// Markdown parsing 결과를 결정하는 canonical 입력 식별자다.
    /// 수식 raster 설정은 포함하지 않으므로 테마/색/scale 변경 때 문서를 유지할 수 있다.
    package struct ParseIdentity: Sendable, Equatable {
        package let markdown: String
        package let dollarMath: LatexDollarMathOptions
        package let wasTruncated: Bool
        var revisionID: UUID? = nil

        func canDisplay(whilePreparing next: Self) -> Bool {
            guard revisionID == next.revisionID else { return false }
            if self == next { return true }
            guard dollarMath == next.dollarMath, !wasTruncated, !next.wasTruncated else { return false }
            return revisionID != nil || isStreamingPrefix(of: next)
        }

        /// `other`가 이 identity의 **스트리밍 append**(같은 파싱 설정, markdown 확장)인가.
        /// 잘린 입력은 표시 상한에서 prefix 관계가 깨지므로 제외한다.
        package func isStreamingPrefix(of other: ParseIdentity) -> Bool {
            revisionID == other.revisionID && dollarMath == other.dollarMath
                && !wasTruncated && !other.wasTruncated
                && Self.hasPrefix(other.markdown, markdown)
        }

        /// `String.hasPrefix`와 같은 판정. 비ASCII 원문은 표준 라이브러리가 grapheme 단위로 비교해
        /// tick마다 누적 원문 전체를 훑는다(시뮬레이터 실측: 3.4 KB에 바이트 비교의 약 6배).
        /// 바이트 prefix이고 자른 자리가 grapheme 경계면 grapheme 열도 같으므로 바로 참이다.
        /// 그 밖(정규화 동치, grapheme 중간 절단)은 표준 판정에 맡긴다.
        private static func hasPrefix(_ string: String, _ prefix: String) -> Bool {
            if string.utf8.starts(with: prefix.utf8) {
                let end = string.utf8.index(string.utf8.startIndex, offsetBy: prefix.utf8.count)
                if end.samePosition(in: string) != nil { return true }
            }
            return string.hasPrefix(prefix)
        }
    }

    package struct Request: Sendable, Equatable {
        /// 과대 원문을 보관하지 않는 canonical bounded input이다.
        package let boundedInput: InputLimits.BoundedInput
        package var markdown: String { boundedInput.text }
        package let dollarMath: LatexDollarMathOptions
        package let pointSize: CGFloat
        package let colorRGBA: UInt32
        package let displayScale: CGFloat
        /// 블록(display) 수식 raster가 필요한가. UIKit 렌더러는 블록 수식을 벡터 뷰로
        /// 그리므로 false를 보낸다 — 아무도 읽지 않는 raster를 만들지 않는다.
        /// 인라인 수식 raster에는 영향이 없다.
        package let rastersDisplayMath: Bool
        var revisionID: UUID? = nil
        package var wasTruncated: Bool { boundedInput.wasTruncated }

        package var parseIdentity: ParseIdentity {
            ParseIdentity(
                markdown: markdown,
                dollarMath: dollarMath,
                wasTruncated: wasTruncated,
                revisionID: revisionID
            )
        }

        /// markdown/파싱 조건을 제외한 raster 설정(크기·색·scale)이 같은가.
        /// 스트리밍 append로 문서가 stale인 동안 이전 이미지를 계속 써도 되는지 판정한다 —
        /// 수식 raster key는 latex source 기준이라 문서 안 위치와 무관하다.
        package func matchesRasterConfiguration(of other: Request) -> Bool {
            pointSize == other.pointSize
                && colorRGBA == other.colorRGBA
                && displayScale == other.displayScale
                && rastersDisplayMath == other.rastersDisplayMath
        }

        package init(
            markdown: String,
            parsesDollarMath: Bool,
            pointSize: CGFloat,
            colorRGBA: UInt32,
            displayScale: CGFloat,
            rastersDisplayMath: Bool = true
        ) {
            self.init(
                boundedInput: InputLimits.bound(markdown),
                dollarMath: LatexDollarMathOptions(parsesDollarMath: parsesDollarMath),
                pointSize: pointSize,
                colorRGBA: colorRGBA,
                displayScale: displayScale,
                rastersDisplayMath: rastersDisplayMath
            )
        }

        package init(
            boundedInput: InputLimits.BoundedInput,
            parsesDollarMath: Bool,
            pointSize: CGFloat,
            colorRGBA: UInt32,
            displayScale: CGFloat,
            rastersDisplayMath: Bool = true
        ) {
            self.init(
                boundedInput: boundedInput,
                dollarMath: LatexDollarMathOptions(parsesDollarMath: parsesDollarMath),
                pointSize: pointSize,
                colorRGBA: colorRGBA,
                displayScale: displayScale,
                rastersDisplayMath: rastersDisplayMath
            )
        }

        /// UI가 public ingress에서 이미 제한한 입력을 재사용하는 경로다.
        /// model/worker/cache 모두 이 canonical form만 보관한다.
        package init(
            boundedInput: InputLimits.BoundedInput,
            dollarMath: LatexDollarMathOptions,
            pointSize: CGFloat,
            colorRGBA: UInt32,
            displayScale: CGFloat,
            rastersDisplayMath: Bool = true
        ) {
            self.boundedInput = boundedInput
            self.dollarMath = dollarMath
            self.pointSize = pointSize
            self.colorRGBA = colorRGBA
            self.displayScale = displayScale
            self.rastersDisplayMath = rastersDisplayMath
        }
    }

    @Published package private(set) var document: ParsedDocument?
    /// `document`가 어느 parsing 입력에서 만들어졌는지 나타낸다.
    /// UI는 현재 Request의 `parseIdentity`와 같을 때만 document를 표시한다.
    @Published package private(set) var parseIdentity: ParseIdentity?
    @Published package private(set) var mathImages: [MathSegment: RenderedMath] = [:]
    /// `mathImages`가 어느 전체 render request(폰트/색/scale 포함)로 만들어졌는지 나타낸다.
    /// UI는 현재 Request와 같을 때만 이 사전을 수식 view에 전달한다.
    @Published package private(set) var imageRequest: Request?
    /// 아직 파싱되지 않은 최신 요청을 표시할 안전한 원문이다.
    /// 과대 입력은 `InputLimits`의 표시 상한으로 잘려 있어 UIKit/SwiftUI fallback에도
    /// 원본 전체 문자열이 전달되지 않는다.
    ///
    /// `@Published`가 아니다. 제출의 변경 알림은 `submit`이 경로마다 정한다.
    /// - 스트리밍 append: 표시 문서·이미지는 그대로 두고 `objectWillChange.send()`를 한 번 낸다
    ///   (이유는 `submit`의 주석).
    /// - 교체·셀 재사용·과대 입력·첫 parse 전 누적: `submit`이 `document = nil`을 대입한다.
    ///   `@Published`는 값이 이미 nil이어도 objectWillChange를 낸다.
    /// - UIKit 최초 표시: `rebuildImmediately()`가 게시를 기다리지 않고 이 값을 동기로 읽는다.
    /// SwiftUI는 이 값을 읽지 않는다 — body가 현재 `Request.markdown`을 직접 쓴다.
    package private(set) var fallbackMarkdown = ""

    private var generation = 0
    private var completedGeneration = 0
    private var worker: CoalescingWorker<Job>?
    private var lastRequest: Request?

    private struct Job: Sendable {
        let generation: Int
        let request: Request
        /// 표시 중인 문서의 스트리밍 append인가. append parse는 `ParseCache`에 넣지 않는다 —
        /// tick마다 누적 원문 전체가 새 키가 되어 다른 셀의 항목을 밀어내고, 그 키는 다시 조회되지 않는다.
        let isStreamingAppend: Bool
    }

    /// 한 번의 게시. 1단계는 문서와 그 시점에 준비된 이미지를, hydration은 이미지만(`document == nil`) 싣는다.
    private struct Publish {
        let generation: Int
        let request: Request
        var document: ParsedDocument?
        let images: [MathSegment: RenderedMath]
    }

    /// 스트리밍 append 게시를 반영할 프레임을 예약한다. 기본값은 `CADisplayLink`, 테스트는 수동 프레임이다.
    private let frameScheduler: DisplayFrame.Scheduler
    /// 다음 프레임을 기다리는 스트리밍 append 게시. 더 새 결과가 오면 바꾼다(latest-wins).
    private var pendingPublish: Publish?

    package init(frameScheduler: @escaping DisplayFrame.Scheduler = { DisplayFrame.next($0) }) {
        self.frameScheduler = frameScheduler
    }

    /// 프레임을 기다리는 게시의 요청. 테스트의 조건 기반 대기용 상태다.
    var pendingFrameRequest: Request? { pendingPublish?.request }

    package func submit(_ request: Request) {
        // 같은 요청 재제출은 무시한다. SwiftUI `.task(id:)`는 뷰가 다시 나타날 때마다
        // 실행되고 트레잇 변경도 같은 값으로 올 수 있다 — 결과가 같으므로
        // 게시(뷰 재구성)도 없어야 한다. 진행 중이면 그 작업이 곧 게시한다.
        guard request != lastRequest else { return }
        let parseIdentityChanged = request.parseIdentity != lastRequest?.parseIdentity
        let isStreamingAppend = parseIdentityChanged
            && parseIdentity?.isStreamingPrefix(of: request.parseIdentity) == true
        lastRequest = request
        generation += 1

        // Markdown/dollar parsing 조건이 바뀌면 cache 결과가 게시되기 전에는 이전 문서를
        // 보이면 안 된다 — 셀 재사용에서 다른 메시지의 문서가 한 프레임 되살아난다.
        //
        // 스트리밍 append와 명시적으로 같은 응답에 속한 수정본은 다음 파싱 결과가
        // 게시될 때까지 이전 렌더(문서 + 이미지)를 유지한다. 매 갱신 원문 fallback으로
        // 되돌리면 화면 전체가 원문 ↔ 렌더를 오가며 출렁인다(데모 실측).
        if parseIdentityChanged {
            let isSameRevision = request.revisionID != nil
                && parseIdentity?.canDisplay(whilePreparing: request.parseIdentity) == true
            if isStreamingAppend || isSameRevision {
                // 문서·이미지는 그대로 두고(fallback이 보이지 않는다) 변경 알림만 한 번 낸다.
                // 실측(iPad 8 A12 60 Hz, 6라운드 교차): 이 알림을 빼면 SwiftUI 스트리밍의 늦은
                // 프레임 초과가 11–35 ms/s 늘었다. iPad Pro M5는 차이가 없었고 UIKit도 나빠지지 않았다.
                // 추정(트레이스 해석, 증명 안 됨): 제출 시점에 알림이 있으면 SwiftUI가 이 tick의 갱신을
                // 프레임 초반 run loop observer flush에서 처리하고, 없으면 UIKit 갱신 순서 안의 늦은
                // dispatchImmediately에서 처리해 렌더 패스를 놓친다.
                // UIKit은 이 알림으로 rebuild를 한 번 더 돌지만 문서가 그대로라 계층·높이 무효화·
                // `onContentSizeChange` 없이 끝나 비용이 작다.
                objectWillChange.send()
            } else {
                document = nil
                parseIdentity = nil
                mathImages = [:]
                imageRequest = nil
            }
            fallbackMarkdown = request.markdown
        } else {
            // 수식 설정만 바뀐 경우: parsed document는 유지하고 이미지만 무효화한다.
            mathImages = [:]
            imageRequest = nil
        }

        // 캐시가 전부 있어도 여기서 동기로 게시하지 않는다(실측). 동기 게시는 셀이
        // 붙는 레이아웃 패스 안에서 리사이즈를 일으키고, UIKit의 contentOffset 보정이
        // 스크롤 제스처 이동량을 매번 상쇄해 위로 스크롤이 얼어붙는다. worker 왕복
        // 뒤 `publishComplete`(단일 게시)로 합쳐지는 것으로 충분하다.
        let job = Job(
            generation: generation,
            request: request,
            isStreamingAppend: isStreamingAppend
        )
        let worker = ensureWorker()
        // generation high-water mark는 worker actor와 같은 turn에서 판정한다.
        // unstructured Task의 도착이 역순이어도 이전 job은 최신 pending을 덮지 못한다.
        Task { await worker.submit(job, generation: job.generation) }
    }

    /// 입력 종료 후 idle 검증용 (테스트).
    /// 마지막으로 제출된 generation의 처리가 끝나고 프레임을 기다리는 게시도 없으면 false가 된다.
    package var hasOutstandingWork: Bool {
        completedGeneration < generation || pendingPublish != nil
    }

    private func ensureWorker() -> CoalescingWorker<Job> {
        if let worker { return worker }
        let created = CoalescingWorker<Job> { [weak self] job in
            await Self.process(job, model: self)
        }
        worker = created
        return created
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == self.generation
    }

    private func markCompleted(_ generation: Int) {
        completedGeneration = max(completedGeneration, generation)
    }

    /// generation 확인과 cache 삽입은 같은 MainActor turn에서 수행한다.
    /// entry의 비용 산정은 worker에서 끝낸 뒤 넘기므로 이 경로는 AST를 순회하지 않는다.
    /// 확인 뒤 worker에서 삽입하면 그 사이 새 요청이 들어와 stale 결과가 남을 수 있다.
    /// internal visibility는 `@testable` stale-cache 계약의 deterministic regression test에도 사용한다.
    func storeParsedDocumentIfCurrent(
        _ entry: ParseCache.PreparedEntry,
        generation: Int
    ) {
        guard isCurrent(generation) else { return }
        ParseCache.shared.store(entry)
    }

    /// internal visibility는 `@testable` 프레임 정렬 계약의 deterministic regression test에도 사용한다.
    func publishImages(
        _ images: [MathSegment: RenderedMath],
        request: Request,
        generation: Int,
        atNextFrame: Bool
    ) {
        publish(
            Publish(generation: generation, request: request, document: nil, images: images),
            atNextFrame: atNextFrame
        )
    }

    /// 문서와 그 시점에 준비된 이미지의 짝 게시.
    ///
    /// 전부 캐시돼 있으면 단일 게시로 끝난다(중간 단계 없음, 뷰 재구성 1회).
    /// 일부만 캐시돼 있으면 **부분 hydration**으로 먼저 게시한다 — 이미 raster된 수식이
    /// 원문으로 되돌아가는 프레임을 만들지 않고, 캐시에 없는 수식만 원문에서 시작한다.
    /// internal visibility는 `publishImages`와 같은 이유다.
    func publishComplete(
        _ parsed: ParsedDocument,
        images: [MathSegment: RenderedMath],
        request: Request,
        generation: Int,
        atNextFrame: Bool
    ) {
        publish(
            Publish(generation: generation, request: request, document: parsed, images: images),
            atNextFrame: atNextFrame
        )
    }

    /// append가 아닌 게시(첫 렌더·교체·셀 재사용·설정 변경)는 즉시 반영한다 — fallback이나 빈 화면을
    /// 한 프레임도 더 보이지 않는다. 스트리밍 append 게시는 다음 프레임 첫머리로 미룬다: 임의 시각에
    /// 반영하면 이어지는 SwiftUI·UIKit 갱신이 프레임 중간에 시작해 렌더 패스를 놓친다(`DisplayFrame`).
    private func publish(_ publish: Publish, atNextFrame: Bool) {
        guard isCurrent(publish.generation) else { return }
        guard atNextFrame else {
            apply(publish)
            return
        }
        var publish = publish
        // 같은 generation의 1단계 게시가 아직 프레임을 기다리면 hydration이 그 문서를 버리지 않게 합친다.
        if publish.document == nil, let pending = pendingPublish, pending.generation == publish.generation {
            publish.document = pending.document
        }
        let needsFrame = pendingPublish == nil
        pendingPublish = publish
        guard needsFrame else { return }
        frameScheduler { [weak self] in self?.applyPendingPublish() }
    }

    /// 프레임 콜백. 기다리는 사이 새 제출이 있었으면 stale이라 버린다 — 그 제출의 결과가 곧 온다.
    private func applyPendingPublish() {
        guard let publish = pendingPublish else { return }
        pendingPublish = nil
        guard isCurrent(publish.generation) else { return }
        apply(publish)
    }

    private func apply(_ publish: Publish) {
        if let document = publish.document {
            self.document = document
            parseIdentity = publish.request.parseIdentity
        }
        mathImages = publish.images
        imageRequest = publish.request
    }

    /// 이 요청이 raster해야 하는 수식 segment (문서 순서, 중복 제거).
    ///
    /// 문단 중간의 표시 수식도 파서가 별도 블록으로 나누므로 display segment는 모두 blockMath다.
    private nonisolated static func rasterSegments(
        for parsed: ParsedDocument,
        request: Request
    ) -> [MathSegment] {
        let all = parsed.allMathSegments
        return request.rastersDisplayMath ? all : all.filter { !$0.kind.isDisplay }
    }

    /// 캐시에 이미 있는 raster와 아직 만들어야 하는 segment를 나눈다.
    /// 필요한 수식이 없으면(블록 수식 제외 후 잔여 0) 둘 다 비어 단일 게시로 이어진다.
    private nonisolated static func cachedImages(
        for parsed: ParsedDocument,
        request: Request
    ) -> (images: [MathSegment: RenderedMath], missing: [MathSegment]) {
        var images: [MathSegment: RenderedMath] = [:]
        var missing: [MathSegment] = []
        for segment in rasterSegments(for: parsed, request: request) {
            if let rendered = MathRenderService.shared.cachedImage(for: renderKey(segment, request)) {
                images[segment] = rendered
            } else {
                missing.append(segment)
            }
        }
        return (images, missing)
    }

    private nonisolated static func renderKey(_ segment: MathSegment, _ request: Request) -> MathRenderKey {
        MathRenderKey(
            latex: segment.latex,
            pointSize: request.pointSize,
            colorRGBA: request.colorRGBA,
            isDisplay: segment.kind.isDisplay,
            displayScale: request.displayScale
        )
    }

    /// `nonisolated`가 이 설계의 핵심이다.
    ///
    /// `RichMarkdownRenderModel`은 `@MainActor`이고 global actor 표시는 **static 멤버에도 적용된다**.
    /// 그래서 `nonisolated` 없이 두면 이 함수 전체가 MainActor에서 실행되고
    /// `RichMarkdownParser.parse`가 main thread를 점유한다(50 KiB에서 p50 약 119ms).
    /// `nonisolated`면 worker executor에서 실행되고 `await model.…`만 MainActor로 hop한다.
    /// 컴파일러가 "no 'async' operations occur within 'await' expression" 경고를 내면
    /// 이 표시가 빠졌다는 신호다.
    private nonisolated static func process(_ job: Job, model: RichMarkdownRenderModel?) async {
        guard let model else { return }
        await run(job, model: model)
        await model.markCompleted(job.generation)
    }

    private nonisolated static func run(_ job: Job, model: RichMarkdownRenderModel) async {
        // service 진입 직후 generation 확인.
        guard await model.isCurrent(job.generation) else { return }

        let cacheKey = ParseCache.shared.key(
            markdown: job.request.markdown,
            dollarMath: job.request.dollarMath,
            wasTruncated: job.request.wasTruncated
        )
        let parsed: ParsedDocument
        if let cached = ParseCache.shared.document(for: cacheKey) {
            parsed = cached
        } else {
            parsed = RichMarkdownParser.parse(
                job.request.boundedInput,
                dollarMath: job.request.dollarMath.core
            )
            // 스트리밍 append는 저장하지 않는다. 스트림의 첫 제출(교체)만 캐시에 남긴다.
            if !job.isStreamingAppend {
                let entry = ParseCache.shared.preparedEntry(parsed, for: cacheKey)
                await model.storeParsedDocumentIfCurrent(entry, generation: job.generation)
            }
        }

        guard await model.isCurrent(job.generation) else { return }

        // 1단계 게시: 캐시된 raster는 즉시 hydration하고, 없는 수식만 원문으로 시작한다.
        // 전부 캐시에 있으면(스트리밍 append의 일반 경우) 이것이 단일 게시다.
        var (images, missing) = cachedImages(for: parsed, request: job.request)
        await model.publishComplete(
            parsed,
            images: images,
            request: job.request,
            generation: job.generation,
            atNextFrame: job.isStreamingAppend
        )
        guard !missing.isEmpty else { return }

        for segment in missing {
            // 각 수식 block 사이에 generation 확인. stale이면 이후 raster·cache 삽입이 없다.
            guard await model.isCurrent(job.generation) else { return }
            if let rendered = await MathRenderService.shared.render(
                key: renderKey(segment, job.request)
            ) {
                images[segment] = rendered
            }
        }

        // 최종 게시 직전 확인.
        guard await model.isCurrent(job.generation) else { return }
        await model.publishImages(
            images,
            request: job.request,
            generation: job.generation,
            atNextFrame: job.isStreamingAppend
        )
    }
}
