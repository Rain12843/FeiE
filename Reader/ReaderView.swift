import SwiftUI
import Combine
import AVFoundation
import MicrosoftCognitiveServicesSpeech
import UniformTypeIdentifiers
import PDFKit
import CoreText
import CryptoKit
import Security

// 轻量级源文件签名：命中缓存只需读取元数据，避免每次为整本 EPUB 重新计算摘要。
// Reader 内的书籍文件为导入后的 UUID 文件；版本号由 structured-v9 控制。
private struct ReaderEPUBSourceStamp: Codable, Equatable {
    let size: Int64
    let modified: TimeInterval

    static func read(from url: URL) throws -> Self {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let number = attributes[.size] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
        let date = (attributes[.modificationDate] as? Date) ?? .distantPast
        return Self(size: number.int64Value, modified: date.timeIntervalSince1970)
    }
}

// 缓存编码与落盘串行、低优先级执行；不让大型 JSON 编码阻塞第一页渲染。
private enum ReaderEPUBCacheWriter {
    static let queue = DispatchQueue(label: "Reader.EPUBCacheWriter", qos: .utility)
}

// MARK: - 阅读页：横向翻页、工具菜单、紧凑可隐藏控制栏
struct ReaderView: View {
    let book: BookItem
    let fileURL: URL
    let cacheURL: URL
    @ObservedObject var store: BookStore

    @ObservedObject private var speech: SpeechManager

    init(book: BookItem, fileURL: URL, cacheURL: URL, store: BookStore) {
        self.book = book
        self.fileURL = fileURL
        self.cacheURL = cacheURL
        self.store = store
        self.speech = store.playbackSpeech
    }
    @StateObject private var voicePreview = VoicePreviewer()
    @Environment(\.dismiss) private var dismissReader
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceReaderMotion
    @AppStorage("Reader.fontSize") private var fontSize: Double = 21
    @AppStorage("Reader.theme") private var theme = "system"
    @Environment(\.colorScheme) private var systemColorScheme

    @State private var sourceText = ""
    @State private var indexedSpeechText: NSString = ""
    @State private var speechTextPieces: [String] = []
    @State private var speechPieceOffsets: [Int?] = []
    @State private var lastSpeechPositionSaved = -100
    @State private var speechJumpToken = UUID()
    @State private var pages: [ReadingPage] = []
    @State private var chapters: [ReaderChapter] = []
    // Only continuous mode uses this independent full-document chapter index.
    @State private var continuousChapters: [ReaderChapter] = []
    @State private var epubHeadings: [EPUBParser.Heading] = []
    @State private var epubStyles: [EPUBParser.StyleRange] = []
    @State private var epubPageBreaks: [Int] = []
    @State private var epubDocumentForLocator: EPUBParser.Document?
    @State private var epubFileDigest: String?
    @State private var tocAnchorOffset: Int? = nil
    @State private var totalLength = 0
    @State private var pageIndex = 0
    @State private var pageSize: CGSize = .zero
    @State private var isLoading = true
    @State private var isPaginating = false
    @State private var showControls = true
    @State private var showToolsMenu = false
    // 目录拖动：临时呈现目标页，但不改变实际阅读位置、朗读或持久化进度。
    @State private var isDirectoryScrubbing = false
    @State private var scrubStartingPage = 0
    @State private var scrubTargetPage = 0
    @State private var scrubRenderedPage = 0
    @State private var scrubLastRenderUptime: TimeInterval = 0
    @State private var scrubFractionalPage: CGFloat = 0
    @State private var scrubPreviousTranslationX: CGFloat = 0
    @State private var scrubChapterStops: [ReaderScrubStop] = []
    @State private var scrubPreviewTitle = ""
    @State private var pendingTool: ReaderTool?
    @State private var bookmarks: [Int] = []
    @State private var contentsTab = 0

    @State private var pdfDocument: PDFDocument?
    @State private var pdfPageIndex = 0
    @State private var pdfChapterStopsCache: [ReaderPDFChapterStop] = []
    @State private var pdfJump: ReaderPDFJump?
    @State private var pdfSearchJump: ReaderPDFSearchJump?
    @State private var searchMatchRange: NSRange?
    @State private var pdfSpeechChunks: [String] = []
    @State private var pdfSpeechPageIndices: [Int?] = []
    @State private var preparingPDFSpeech = false
    @State private var pdfSpeechToken = UUID()

    @AppStorage("Reader.speechRate") private var speechRate: Double = 1.0
    @AppStorage("Reader.microsoftVoiceID") private var voiceID = MicrosoftVoices.defaultID
    @State private var showAzureSettings = false
    @State private var activeTool: ReaderTool?
    @State private var searchQuery = ""
    @State private var searchResults: [ReaderSearchResult] = []
    @State private var searching = false
    @State private var searchToken = UUID()
    @State private var loadToken = UUID()
    @State private var pageToken = UUID()
    @State private var paginationCancellation = ReaderPaginationCancellation()
    @State private var errorMessage = ""
    @State private var showingError = false
    @State private var lastReportedSpeechError: String?
    @State private var lastReportedSpeechErrorTime: TimeInterval = 0

    private let speeds: [Double] = [1.0, 1.1, 1.2, 1.3, 1.4, 1.5]
    @AppStorage("Reader.pageEffect") private var pageEffectRaw = ReaderPageEffect.slide.rawValue
    @State private var paginationGeneration = UUID()
    @State private var continuousSourceRevision = UUID()
    @State private var scrollJump: ReaderScrollJump?
    @State private var scrollReadingOffset: Int?
    @State private var scrollIsInteracting = false
    @State private var spokenParagraph: NSRange?
    // 区分语音驱动的翻页与手势翻页，防止自动翻页反复重启朗读队列。
    @State private var speechDrivenPageIndex: Int?
    @State private var speechDrivenPDFPageIndex: Int?
    @StateObject private var mediaCoordinator = ReaderMediaCoordinator()
    // Delay navigation cleanup to distinguish a genuine Back action from a lock/background transition.
    @State private var readerDisappearanceToken: UUID?
    @State private var didConfigureReader = false
    // 极大 TXT 不允许一次性构建几千页 CoreText 对象，以 TextKit 分窗滚动展示。
    private var isVeryLargeTXT: Bool { book.fileType == "txt" && totalLength > 2_500_000 }
    private var pageEffect: ReaderPageEffect {
        if isVeryLargeTXT { return .scroll }
        return ReaderPageEffect(rawValue: pageEffectRaw) ?? .slide
    }
    // All reading effects hand over a single book-wide UTF-16 anchor.
    // The old page index remains a renderer detail, never a source of truth.
    private func clampedReadingOffset(_ offset: Int) -> Int {
        let length = max(totalLength, (sourceText as NSString).length)
        return min(max(0, offset), max(0, length - 1))
    }

    private func pagedReadingOffset() -> Int {
        guard pages.indices.contains(pageIndex) else {
            return clampedReadingOffset(tocAnchorOffset ??
                (UserDefaults.standard.object(forKey: offsetKey) as? Int ?? 0))
        }
        let remembered = UserDefaults.standard.object(forKey: offsetKey) as? Int
        let anchor = tocAnchorOffset ?? remembered
        if let anchor, pageIndex(at: anchor, in: pages) == pageIndex {
            return clampedReadingOffset(anchor)
        }
        return clampedReadingOffset(pages[pageIndex].offset)
    }

    private func handoffReadingEffect(from oldRaw: String, to newRaw: String) {
        // EPUB/TXT 共用完整 UTF-16 坐标：滑动、淡入淡出和滚动切换时保留原文位置。
        guard pdfDocument == nil, !sourceText.isEmpty,
              let oldEffect = ReaderPageEffect(rawValue: oldRaw),
              let newEffect = ReaderPageEffect(rawValue: newRaw),
              oldEffect != newEffect else { return }
        let position = clampedReadingOffset(oldEffect == .scroll
            ? (scrollReadingOffset ?? tocAnchorOffset ??
               (UserDefaults.standard.object(forKey: offsetKey) as? Int ?? 0))
            : pagedReadingOffset())
        // Persist before the destination renderer is constructed.
        scrollIsInteracting = false
        scrollReadingOffset = position
        tocAnchorOffset = position
        UserDefaults.standard.set(position, forKey: offsetKey)
        #if DEBUG
        print("[ReaderLocation] 模式切换 \(oldRaw) -> \(newRaw)，UTF16=\(position)")
        #endif
        if newEffect == .scroll {
            scrollJump = ReaderScrollJump(pageIndex: pageIndex, utf16Offset: position)
            // 切到连续滚动时取消过时的整本分页任务。
            requestPagination()
        } else if oldEffect == .scroll || pages.isEmpty || isPaginating {
            // 从滚动模式恢复时字号/视口可能已经变化，必须重新测量。
            requestPagination()
        }
        // 滑动与淡入淡出共享已经生成的 CoreText 页面，切换无需重复排版。
        if newEffect != .scroll && !pages.isEmpty {
            let target = pageIndex(at: position, in: pages)
            // A mode change is not a manual turn; never trigger an Azure seek.
            if target != pageIndex { speechDrivenPageIndex = target }
            pageIndex = target
            paginationGeneration = UUID()
        }
    }

    private var offsetKey: String { "Reader.offset.\(book.id.uuidString)" }
    private var legacyKey: String { "Reader.progress.\(book.id.uuidString)" }
    private var bookmarkKey: String { "Reader.bookmarks.\(book.id.uuidString)" }
    private var speechOffsetKey: String { "Reader.speechPosition.\(book.id.uuidString)" }

    private var preferredScheme: ColorScheme? {
        switch theme {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
    private var effectiveDark: Bool {
        ReaderPlaybackAppearance.resolve(
            preference: theme,
            systemIsDark: systemColorScheme == .dark
        ).isDark
    }
    private var readingBackground: Color { effectiveDark ? .black : .white }
    private var readingForeground: Color { effectiveDark ? .white : .black }
    // 顶部操作栏在浅色阅读页上使用轻灰底和更清晰的分隔线，正文背景不变。
    private var readingHeaderBackground: Color {
        effectiveDark ? readingBackground.opacity(0.96)
        : readingBackground
    }
    private var readingHeaderDivider: Color {
        effectiveDark ? readingForeground.opacity(0.10) : Color.black.opacity(0.18)
    }
    private var readingHeaderDividerHeight: CGFloat { effectiveDark ? 0.5 : 0.7 }

    private var currentLocation: Int {
        if pdfDocument != nil { return pdfPageIndex }
        if pageEffect == .scroll { return visibleScrollOffset }
        guard pages.indices.contains(pageIndex) else { return 0 }
        return pages[pageIndex].offset
    }
    private var currentBookmark: Int? {
        if pdfDocument != nil { return bookmarks.first(where: { $0 == pdfPageIndex }) }
        if pageEffect == .scroll { return bookmarks.first(where: { $0 == visibleScrollOffset }) }
        guard pages.indices.contains(pageIndex) else { return nil }
        let start = pages[pageIndex].offset
        let end = pageIndex + 1 < pages.count ? pages[pageIndex + 1].offset : totalLength
        return bookmarks.first(where: { $0 >= start && $0 < end })
    }

    private var percentRead: Int {
        if let doc = pdfDocument {
            if doc.pageCount <= 1 { return store.readingStatus(book).percent }
            if pdfPageIndex == doc.pageCount - 1 { return 100 }
            return Int(Double(pdfPageIndex) / Double(doc.pageCount - 1) * 100)
        }
        if pageEffect == .scroll, totalLength > 0 {
            return min(100, Int(Double(visibleScrollOffset) / Double(totalLength) * 100))
        }
        guard !pages.isEmpty else { return store.readingStatus(book).percent }
        return ReaderNavigationResolver.isCompletedPage(index: pageIndex, count: pages.count, isPaginating: isPaginating) ? 100 : Int(
            Double(pages[pageIndex].offset) / Double(max(1, totalLength)) * 100
        )
    }

    private var voiceTitle: String { MicrosoftVoices.name(for: voiceID) }

    // 顶部书名的播放状态，暂停时立即恢复透明底色。
    private var isNarrationPlaying: Bool {
        speech.isActive && !speech.isPaused
    }

    // 连续阅读的屏幕位置是唯一的阅读历史坐标；朗读位置独立维护。
    // 不依赖 CoreText 页边界，也不以语音播放位置替换用户看到的章节。
    private var visibleScrollOffset: Int {
        let length = max(totalLength, (sourceText as NSString).length)
        let saved = UserDefaults.standard.object(forKey: offsetKey) as? Int ?? 0
        return min(max(0, scrollReadingOffset ?? tocAnchorOffset ?? saved), max(0, length - 1))
    }

    private var displayedChapters: [ReaderChapter] {
        (pageEffect == .scroll || chapters.isEmpty) && !continuousChapters.isEmpty
            ? continuousChapters : chapters
    }

    private func scrollChapter(at offset: Int) -> ReaderChapter? {
        displayedChapters.last { chapter in
            let start = chapter.offset >= 0 ? chapter.offset :
                (pages.indices.contains(chapter.location) ? pages[chapter.location].offset : Int.max)
            return start <= offset
        }
    }

    // 底部始终显示所在章节名，而不是页面编号。优先以实际朗读位置为准；
    // 手动目录跳转保存的锚点仅在仍位于当前可见页时才使用。
    private var bottomChapterTitle: String {
        if pdfDocument != nil {
            return pdfChapterStopsCache.last(where: { $0.page <= pdfPageIndex })?.title ?? book.title
        }
        if pageEffect == .scroll {
            return scrollChapter(at: visibleScrollOffset)?.title ?? book.title
        }
        guard pages.indices.contains(pageIndex), !chapters.isEmpty else { return book.title }
        let pageStart = pages[pageIndex].offset
        let pageEnd = pageIndex + 1 < pages.count
            ? pages[pageIndex + 1].offset : totalLength
        let position: Int
        if speech.isActive, let spoken = speech.readingUTF16Position,
           spoken >= pageStart, spoken < pageEnd {
            position = spoken
        } else if let anchor = tocAnchorOffset,
                  anchor >= pageStart, anchor < pageEnd {
            position = anchor
        } else if let saved = UserDefaults.standard.object(forKey: offsetKey) as? Int,
                  saved >= pageStart, saved < pageEnd {
            position = saved
        } else {
            position = pageStart
        }
        return chapters.last(where: { chapter in
            let start = chapter.offset >= 0 ? chapter.offset :
                (pages.indices.contains(chapter.location) ? pages[chapter.location].offset : 0)
            return start <= position
        })?.title ?? book.title
    }

    // 原有页码逻辑保留给 PDF 状态及顶部隐藏后的章节统计使用。
    private var pageCounterText: String {
        if let doc = pdfDocument {
            return "\(min(pdfPageIndex + 1, max(1, doc.pageCount)))/\(max(1, doc.pageCount))"
        }
        if isPaginating { return "\(pageIndex + 1)/…" }
        return "\(min(pageIndex + 1, max(1, pages.count)))/\(max(1, pages.count))"
    }

    // TXT 与 EPUB 使用相同的正文留白和段落排版。
    private var readingSideInset: CGFloat { 36 }

    // 三种阅读效果共享同一套页码、书签、进度和朗读起点。
    @ViewBuilder private var textReadingView: some View {
        switch pageEffect {
        case .slide:
            ReaderSlidingPager(
                pages: pages,
                selection: $pageIndex,
                generation: paginationGeneration,
                highlightedParagraph: spokenParagraph,
                darkHighlight: effectiveDark,
                searchMatchRange: searchMatchRange,
                onSingleTap: toggleControls,
                onDoubleTap: startTextSpeech,
                onLinkTap: goToTextOffset
            )
            .padding(.horizontal, readingSideInset)
            .padding(.top, 10)
            .padding(.bottom, 53)

        case .fade:
            ZStack {
                ReaderPageView(
                    page: pages[pageIndex].attributedText,
                    pageOffset: pages[pageIndex].offset,
                    highlightedParagraph: spokenParagraph,
                    darkHighlight: effectiveDark,
                    searchMatchRange: searchMatchRange,
                    onSingleTap: toggleControls,
                    onDoubleTap: { localOffset in
                        startTextSpeech(at: pages[pageIndex].offset + localOffset)
                    },
                    onSwipe: turnPage,
                    onLinkTap: goToTextOffset
                )
                .id(pageIndex)
                .transition(.opacity)
            }
            .padding(.horizontal, readingSideInset)
            .padding(.top, 10)
            .padding(.bottom, 53)

        case .scroll:
            // Dedicated TextKit 2 continuous layout: no ReadingPage rendering or
            // page-boundary line maps. The existing paginator remains available to
            // other modes and for the shared TOC/progress compatibility index.
            ReaderContinuousTextView(
                bookID: book.id,
                sourceRevision: continuousSourceRevision,
                text: sourceText,
                fontSize: CGFloat(min(32, max(12, fontSize))),
                isDark: effectiveDark,
                publisherLayout: true,
                headings: epubHeadings,
                styles: epubStyles,
                horizontalInset: readingSideInset,
                initialOffset: scrollReadingOffset ?? tocAnchorOffset ??
                    (UserDefaults.standard.object(forKey: offsetKey) as? Int),
                jumpID: scrollJump?.id,
                jumpOffset: scrollJump?.utf16Offset ?? scrollJump.flatMap { jump in
                    pages.indices.contains(jump.pageIndex) ? pages[jump.pageIndex].offset : nil
                },
                viewportDirection: scrollJump?.viewportDirection,
                searchMatch: searchMatchRange,
                highlightedParagraph: spokenParagraph,
                onSingleTap: toggleControls,
                onDoubleTap: startTextSpeech,
                onVisiblePosition: { offset in
                    // Pure browsing: update history and chapter metadata without seeking Azure.
                    updateContinuousVisibleOffset(offset)
                },
                onUserScrollPosition: { offset in
                    scrollIsInteracting = false
                    commitScrollReadingOffset(offset)
                },
                onUserScrollActivity: { scrollIsInteracting = $0 }
            )
        }
    }

    // 通过一个独立的只读页面进行实时预览；拖动不触发 pageIndex 的 onChange，
    // 不调用整本分页，不保存进度，也不触发 Azure 语音跳转。
    @ViewBuilder private var liveDirectoryPagePreview: some View {
        if let document = pdfDocument {
            ReaderPDFScrubPreview(document: document, page: scrubRenderedPage)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isVirtualScrollScrub && !sourceText.isEmpty {
            // 滚动模式不进行整本预分页；预览当前进度附近的原文，松手后跳转。
            let index = min(max(0, Int(Double(scrubRenderedPage) / 1000.0 *
                Double(max(0, totalLength - 1)))), max(0, totalLength - 1))
            let nsText = sourceText as NSString
            let length = min(320, max(0, nsText.length - index))
            ScrollView {
                Text(length > 0 ? nsText.substring(with: NSRange(location: index, length: length)) : "")
                    .font(.system(size: CGFloat(min(32, max(12, fontSize)))))
                    .lineSpacing(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
            }
        } else if pages.indices.contains(scrubRenderedPage) {
            ReaderPageView(
                page: pages[scrubRenderedPage].attributedText,
                pageOffset: pages[scrubRenderedPage].offset,
                highlightedParagraph: nil,
                darkHighlight: effectiveDark,
                onSingleTap: {},
                onDoubleTap: { _ in },
                onSwipe: { _ in },
                onLinkTap: nil,
                swipeEnabled: false
            )
            .padding(.horizontal, readingSideInset)
            .padding(.top, 10)
            .padding(.bottom, 53)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    
    // MARK: - 阅读页面加载封面

    private var loadingBookCoverView: some View {
        VStack(spacing: 18) {
            Group {
                if let cover = store.coverImage(for: book) {
                    Image(uiImage: cover)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        Color(
                            red: 0.20,
                            green: 0.37,
                            blue: 0.61
                        )

                        Text(book.title)
                            .font(.system(size: 21, weight: .semibold))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white)
                            .padding(18)
                    }
                }
            }
            .frame(width: 168, height: 238)
            .clipShape(
                RoundedRectangle(
                    cornerRadius: 8,
                    style: .continuous
                )
            )
            .shadow(
                color: .black.opacity(0.16),
                radius: 14,
                y: 7
            )

        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在打开图书：\(book.title)")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }


    // 将阅读画布与状态监听拆开，减少 SwiftUI 对超大 body 表达式的类型推导压力。
    private var readerCanvas: some View {
        GeometryReader { geometry in
            readerCanvasContent(geometry)
        }
    }

    private func readerCanvasContent(_ geometry: GeometryProxy) -> some View {
        ZStack(alignment: .top) {
            readerMainContent(geometry: geometry)

            readerNavigationHeader
                .zIndex(30)

            readerChapterCounterOverlay
        }
        .frame(width: geometry.size.width, height: geometry.size.height)
        .onAppear {
            updatePageSize(CGSize(
                width: geometry.size.width,
                height: max(150, geometry.size.height - 50)
            ))
        }
        .onChange(of: geometry.size) { _, newValue in
            updatePageSize(CGSize(
                width: newValue.width,
                height: max(150, newValue.height - 50)
            ))
        }
    }

    private func readerMainContent(geometry: GeometryProxy) -> some View {
        ZStack(alignment: .bottom) {
            readingBackground.ignoresSafeArea()
            readerPageContent
                .overlay {
                    if !isLoading && !isPaginating && !showToolsMenu && activeTool == nil && !isDirectoryScrubbing {
                        HStack(spacing: 0) {
                            readerEdgePageButton(-1)
                            Spacer(minLength: 0)
                            readerEdgePageButton(1)
                        }
                        .padding(.top, 10)
                        .padding(.bottom, 53)
                    }
                }
            readerDirectoryPreviewOverlay
            readerBookmarkOverlay
            readerBottomChapterOverlay
            readerToolsMenuOverlay
        }
        .frame(
            width: geometry.size.width,
            height: max(150, geometry.size.height - 50)
        )
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    @ViewBuilder
    private var readerPageContent: some View {
        if let document = pdfDocument {
            PDFReaderView(
                document: document,
                currentPageIndex: $pdfPageIndex,
                jump: pdfJump,
                searchJump: pdfSearchJump,
                onTap: toggleControls,
                effect: pageEffect
            )
            .id(pageEffect.rawValue)
        } else if pageEffect == .scroll && !sourceText.isEmpty {
            // EPUB 与 TXT 共享原有 TextKit 连续滚动；分页使用 CoreText + UIKit。
            textReadingView
        } else if (isLoading || isPaginating) && !pages.indices.contains(pageIndex) {
            loadingBookCoverView
        } else if pages.indices.contains(pageIndex) {
            textReadingView
        } else {
            Text("暂无可阅读内容")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var readerDirectoryPreviewOverlay: some View {
        if isDirectoryScrubbing {
            liveDirectoryPagePreview
                .background(readingBackground)
                .allowsHitTesting(false)
                .zIndex(1)
        }
    }

    @ViewBuilder
    private var readerBookmarkOverlay: some View {
        if !isLoading && !isPaginating && currentBookmark != nil {
            Image(systemName: "bookmark.fill")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.red)
                .frame(width: 32, height: 32)
                .padding(.leading, 14)
                .padding(.bottom, 11)
                .frame(
                    maxWidth: .infinity,
                    maxHeight: .infinity,
                    alignment: .bottomLeading
                )
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var readerBottomChapterOverlay: some View {
        if !isLoading && (pageEffect == .scroll || !isPaginating) {
            Text(bottomChapterTitle)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(readingForeground.opacity(0.65))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 58)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity)
                .opacity(isDirectoryScrubbing ? 0 : 1)
                .allowsHitTesting(false)
                .accessibilityLabel("当前章节：\(bottomChapterTitle)")
        }
    }

    @ViewBuilder
    private var readerToolsMenuOverlay: some View {
        if showToolsMenu {
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(reduceReaderMotion ? nil : .easeOut(duration: 0.20)) {
                        showToolsMenu = false
                    }
                }
                .zIndex(10)

            ReaderMenuRevealHost { expanded in
                readingToolsPopover(expanded: expanded)
            }
            .transition(.opacity.combined(with:
                .scale(scale: 0.94, anchor: .topTrailing)))
            .padding(.top, 9)
            .padding(.trailing, 15)
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: .topTrailing
            )
            // 拖动期间保留目录卡片原位，进度条和章节卡片就在这里。
            // 手势始终属于同一个目录卡片，避免开始拖动时丢失识别器。
            .zIndex(11)
        }
    }

    @ViewBuilder
    private var readerChapterCounterOverlay: some View {
        if !isLoading && (pageEffect == .scroll || !isPaginating) {
            Text(pageCounterText)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(readingForeground.opacity(0.63))
                .frame(maxWidth: .infinity)
                .padding(.top, 18)
                .opacity(showControls ? 0 : 1)
                .allowsHitTesting(false)
                .animation(
                    reduceReaderMotion ? nil : .easeInOut(duration: 0.23),
                    value: showControls
                )
                .accessibilityLabel("页码 \(pageCounterText)")
                .zIndex(29)
        }
    }

    private var readerPresentationView: some View {
        readerCanvas
            .background(readingBackground)
            .foregroundStyle(readingForeground)
            .preferredColorScheme(preferredScheme)
            // 始终隐藏 UIKit 系统导航栏，避免显示/隐藏时改变安全区域和正文排版。
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: $activeTool) { tool in
                switch tool {
                case .contents: contentsSheet
                case .search: searchSheet
                case .themeFont: themeFontSheet
                }
            }

    }

    private var readerSetupEventsView: some View {
        readerPresentationView
            .onAppear {
                readerDisappearanceToken = nil
                if !didConfigureReader {
                    didConfigureReader = true
                    configureReaderOnAppear()
                } else {
                    markLiveActivityCommandRouterReadyIfPossible()
                    if speech.isActive { syncReaderMedia(forceUpdate: true) }
                }
            }
            .onChange(of: isLoading) { _, loading in
                if !loading && !isPaginating {
                    markLiveActivityCommandRouterReadyIfPossible()
                }
            }
            .onChange(of: isPaginating) { _, paginating in
                if !paginating && !isLoading {
                    markLiveActivityCommandRouterReadyIfPossible()
                }
            }
            .onReceive(speech.$lastError.compactMap { $0 }) { failure in
                reportSpeechError(failure)
                // @Published publishes during willSet; clear after its setter
                // completes to avoid reattaching subscribers replaying an old alert.
                DispatchQueue.main.async {
                    speech.clearLastError(ifMatches: failure)
                }
            }
            .onReceive(speech.$isPaused) { paused in
                // 暂停期间清空着色，并保存实际已播报位置，避免每几个字写一次磁盘。
                if paused {
                    spokenParagraph = nil
                    if let position = speech.readingUTF16Position {
                        lastSpeechPositionSaved = position
                        UserDefaults.standard.set(position, forKey: speechOffsetKey)
                    }
                }
            }
    }

    private var readerMediaEventsView: some View {
        readerSetupEventsView
            .onReceive(store.$books) { updatedBooks in
                // Metadata scanning may discover the real EPUB/PDF cover after narration starts.
                // Re-run only when the current book's cover source changes.
                guard speech.isActive,
                      let latestBook = updatedBooks.first(where: { $0.id == book.id }) else { return }
                let sourceKey = ReaderMediaCoordinator.coverSource(for: latestBook)
                if sourceKey != mediaCoordinator.lastCoverSourceKey {
                    syncReaderMedia(forceUpdate: true)
                }
            }
            .onReceive(voicePreview.$lastError.compactMap { $0 }) { failure in
                reportSpeechError(failure)
                DispatchQueue.main.async {
                    voicePreview.clearLastError(ifMatches: failure)
                }
            }
            .sheet(isPresented: $showAzureSettings) { azureSettingsSheet }
    }

    private var readerPreferenceEventsView: some View {
        readerMediaEventsView
            .onChange(of: showToolsMenu) { _, shown in
                if !shown, let tool = pendingTool {
                    pendingTool = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
                        activeTool = tool
                    }
                }
            }
            .onChange(of: fontSize) { _, _ in requestPagination() }
            .onChange(of: theme) { _, _ in
                // Reading theme must not repaint the system-owned media player.
                requestPagination()
            }
            .onChange(of: pageEffectRaw) { oldEffect, newEffect in
                handoffReadingEffect(from: oldEffect, to: newEffect)
                // 更换 PDF 翻页控件前保存真实页码；新 PDFView 以此重建。
                if let doc = pdfDocument, doc.pageCount > 0 {
                    let retained = min(max(0, pdfPageIndex), doc.pageCount - 1)
                    UserDefaults.standard.set(retained, forKey: legacyKey)
                    pdfJump = ReaderPDFJump(pageIndex: retained)
                }
            }
            .onChange(of: systemColorScheme) { _, _ in
                if theme == "system" { requestPagination() }
            }
    }

    private var readerProgressEventsView: some View {
        readerPreferenceEventsView
            .onReceive(speech.readingPositionEvents) { position in
                handleSpeechReadingPositionChange(position)
            }
            .onReceive(speech.readingPDFPageEvents) { position in
                handleSpeechPDFPageChange(position)
            }
            .onChange(of: pageIndex) { old, new in
                handleReaderPageIndexChange(from: old, to: new)
            }
            .onChange(of: pdfPageIndex) { old, position in
                handleReaderPDFPageIndexChange(from: old, to: position)
            }
    }

    var body: some View {
        readerProgressEventsView
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    // If a lock/Home transition caused onDisappear, cancel its
                    // pending navigation cleanup before the app can be suspended.
                    readerDisappearanceToken = nil
                }
                if phase == .background {
                    persistReaderStateForBackground()
                } else if phase == .active {
                    // Resume any command that was queued while the app was suspended.
                    markLiveActivityCommandRouterReadyIfPossible()
                    if speech.isActive {
                        mediaCoordinator.retryMissingArtwork()
                        // Reassert the persisted theme and current audio state after unlocking.
                        syncReaderMedia(forceUpdate: true)
                    }
                }
            }
            .onDisappear {
                // SwiftUI may call onDisappear before scenePhase becomes .inactive
                // while locking the phone. A delayed recheck prevents unwanted stop().
                persistReaderStateForBackground()
                let token = UUID()
                readerDisappearanceToken = token
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    guard readerDisappearanceToken == token else { return }
                    readerDisappearanceToken = nil
                    if scenePhase == .active, UIApplication.shared.applicationState == .active {
                        handleReaderDisappearance()
                    } else {
                        persistReaderStateForBackground()
                    }
                }
            }
            .alert("操作失败", isPresented: $showingError) {
                Button("确定", role: .cancel) {}
            } message: {
                Text(errorMessage)
            }
    }

    private func configureReaderOnAppear() {
        if store.playbackBookID != book.id {
            speech.onPlaybackStateChange = nil
            speech.onAudiblePositionChange = nil
            if let previous = store.playbackBookID {
                ReaderLiveActivityCommandRouter.shared.unregister(bookID: previous.uuidString)
                ReaderNowPlayingManager.shared.clear(bookID: previous.uuidString)
            }
            speech.stop()
            store.playbackBookID = book.id
        }
        // Retire cards created by earlier versions even before narration starts.
        ReaderLiveActivityManager.shared.end()
        // 将旧版本 0.75～3.0× 的速度迁移到新版六档范围。
        if !speeds.contains(where: { abs($0 - speechRate) < 0.001 }) {
            speechRate = 1.0
        }
        // 移除旧版 Apple 本地语音的持久化设置；此后只使用微软音色 ID。
        UserDefaults.standard.removeObject(forKey: "Reader.voiceID")
        bookmarks = UserDefaults.standard.array(forKey: bookmarkKey) as? [Int] ?? []
        if !MicrosoftVoices.isSupported(voiceID) {
            voiceID = MicrosoftVoices.defaultID
        }
        speech.onPlaybackStateChange = {
            if self.speech.isActive {
                // Keep native lock-screen transport controls consistent even if
                // SwiftUI observation, chapter lookup or artwork work is delayed.
                ReaderNowPlayingManager.shared.publishPlaybackState(
                    bookID: self.book.id.uuidString,
                    isPlaying: self.speech.isActive && !self.speech.isPaused
                )
                self.syncReaderMedia()
            } else if !self.preparingPDFSpeech {
                self.endReaderMedia()
            }
        }
        speech.onAudiblePositionChange = {
            if let position = self.speech.readingUTF16Position,
               abs(position - self.lastSpeechPositionSaved) >= 80 {
                self.lastSpeechPositionSaved = position
                UserDefaults.standard.set(position, forKey: self.speechOffsetKey)
            }
            // Background audio engine is authoritative, not SwiftUI onReceive.
            if self.speech.isActive { self.syncReaderMedia() }
        }
        ReaderLiveActivityCommandRouter.shared.register(bookID: book.id.uuidString, synchronize: {
            await ReaderLiveActivityManager.shared.waitForPendingUpdates()
        }) { command in
            self.handleLiveActivityCommand(command)
        }
        loadBook()
    }

    private func handleSpeechReadingPositionChange(_ position: Int?) {
        // 不丢弃最后一次词边界事件；DOM 层去重段落并单独跟随当前朗读位置。
        followSpokenText(at: position)
        if let position, abs(position - lastSpeechPositionSaved) >= 80 {
            lastSpeechPositionSaved = position
            UserDefaults.standard.set(position, forKey: speechOffsetKey)
        }
        // 使用朗读引擎已确认的实际播报位置同步锁屏/灵动岛进度。
        syncReaderMedia()
    }

    private func handleSpeechPDFPageChange(_ position: Int?) {
        guard let position, let doc = pdfDocument, doc.pageCount > 0 else { return }
        let target = min(max(0, position), doc.pageCount - 1)
        guard target != pdfPageIndex else { return }
        speechDrivenPDFPageIndex = target
        pdfPageIndex = target
        pdfJump = ReaderPDFJump(pageIndex: target)
    }

    private func handleReaderPageIndexChange(from old: Int, to new: Int) {
        syncReaderMedia()
        guard old != new else { return }
        // Continuous scroll pageIndex is compatibility metadata only, not a page turn.
        // In particular it must never seek Azure or overwrite the scroll locator.
        if pageEffect == .scroll { return }
        // 后台整本分页与记忆位置恢复，不是用户主动跳页。
        // 阻止初次定位过程中误写第一页或重启朗读。
        if isPaginating { return }
        if let manual = tocAnchorOffset, pageIndex(at: manual, in: pages) != new {
            tocAnchorOffset = nil
        }
        if pages.indices.contains(new) {
            let shared = pagedReadingOffset()
            tocAnchorOffset = shared
            scrollReadingOffset = shared
        }
        saveProgress()
        if speechDrivenPageIndex == new {
            speechDrivenPageIndex = nil
            return
        }
        speechDrivenPageIndex = nil
        // Any user-initiated page turn is a real seek, in all three page modes.
        // Speech-driven page following is excluded by the guard above.
        if pages.indices.contains(new) {
            let requested = (tocAnchorOffset.flatMap { position in
                pageIndex(at: position, in: pages) == new ? position : nil
            }) ?? pages[new].offset
            UserDefaults.standard.set(requested, forKey: speechOffsetKey)
            lastSpeechPositionSaved = requested
            if speech.isActive {
                let paused = speech.isPaused
                if pageEffect == .scroll {
                    // Debounce rapid vertical scrolling; do not spawn Azure requests
                    // for every intermediate visible page.
                    let token = UUID()
                    speechJumpToken = token
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) {
                        guard speechJumpToken == token, pageIndex == new,
                              speech.isActive else { return }
                        startTextSpeech(at: requested, startPaused: paused)
                    }
                } else {
                    startTextSpeech(at: requested, startPaused: paused)
                }
            }
        }
    }

    // Receives the real first visible text character (also during inertial scrolling).
    // Do not start/seek speech here: only an explicit user scroll completion may seek.
    private func updateContinuousVisibleOffset(_ offset: Int) {
        guard pageEffect == .scroll, !sourceText.isEmpty else { return }
        let length = max(totalLength, (sourceText as NSString).length)
        let bounded = min(max(0, offset), max(0, length - 1))
        guard scrollReadingOffset != bounded else { return }
        scrollReadingOffset = bounded
        tocAnchorOffset = bounded
        // No pageIndex writes during scrolling; they can re-enter the old pager
        // and overwrite our independent reading anchor.
        // Persist intermediate positions so locking or killing during momentum
        // scrolling does not restore an older chapter. One inexpensive integer write.
        UserDefaults.standard.set(bounded, forKey: offsetKey)
    }

    private func commitScrollReadingOffset(_ offset: Int) {
        guard pageEffect == .scroll, !sourceText.isEmpty else { return }
        let bounded = clampedReadingOffset(offset)
        updateContinuousVisibleOffset(bounded)
        // Keep the old page index in sync only at the end of a gesture, so
        // transitions back to slide/fade have an immediately usable renderer page.
        if !pages.isEmpty {
            let target = pageIndex(at: bounded, in: pages)
            if target != pageIndex {
                speechDrivenPageIndex = target
                pageIndex = target
            }
        }
        UserDefaults.standard.set(bounded, forKey: offsetKey)
        saveEPUBLocator(bounded)
        store.recordProgress(book, location: bounded,
            total: max(totalLength, (sourceText as NSString).length),
            atEnd: bounded >= max(0, (sourceText as NSString).length - 1))
        // Browsing never seeks Azure. An explicit tap to narrate owns audio position.
    }

    private func handleReaderPDFPageIndexChange(from old: Int, to position: Int) {
        guard let doc = pdfDocument, doc.pageCount > 0 else { return }
        store.recordProgress(
            book,
            location: position,
            total: max(1, doc.pageCount - 1),
            atEnd: doc.pageCount > 1 && position == doc.pageCount - 1
        )
        UserDefaults.standard.set(position, forKey: legacyKey)
        if old != position && !isLoading {
            // PDF 正文朗读自动翻页，不停止/重新合成语音。
            if speechDrivenPDFPageIndex == position {
                speechDrivenPDFPageIndex = nil
                syncReaderMedia()
                return
            }
            speechDrivenPDFPageIndex = nil
            let keepReading = speech.isActive || preparingPDFSpeech
            let shouldRemainPaused = speech.isActive && speech.isPaused
            // 让旧页面的后台文字提取结果失效，避免翻页后读错页。
            pdfSpeechToken = UUID()
            preparingPDFSpeech = false
            speech.stop()
            pdfSpeechChunks = []
            pdfSpeechPageIndices = []
            if keepReading { preparePDFSpeech(startPaused: shouldRemainPaused) }
        }
        syncReaderMedia()
    }

    private func persistReaderStateForBackground() {
        // Lock/Home transitions must not stop Azure/PCM playback. Persist only small values;
        // do not trigger a new pagination pass or a BookStore refresh during the transition.
        if let position = speech.readingUTF16Position {
            lastSpeechPositionSaved = position
            UserDefaults.standard.set(position, forKey: speechOffsetKey)
        }
        if pdfDocument != nil {
            UserDefaults.standard.set(pdfPageIndex, forKey: legacyKey)
        } else if pageEffect == .scroll && !sourceText.isEmpty {
            UserDefaults.standard.set(visibleScrollOffset, forKey: offsetKey)
        } else if pages.indices.contains(pageIndex) {
            UserDefaults.standard.set(pagedReadingOffset(), forKey: offsetKey)
        }
    }

    private func handleReaderDisappearance() {
        guard store.playbackBookID == book.id else { return }
        isDirectoryScrubbing = false
        voicePreview.stop()
        persistReaderStateForBackground()
        // Keep the current reader's transport callbacks alive while its shared
        // engine plays (or is paused) on the shelf. Reopening rebinds the callbacks.
        if speech.isActive { return }
        // 优先完成系统返回过渡。不要在导航动画同一帧同步刷新书架。
        let departingPDF = pdfDocument
        let departingPDFIndex = pdfPageIndex
        let departingTotal = totalLength
        let departingOffset: Int? = !sourceText.isEmpty
            ? (pageEffect == .scroll ? visibleScrollOffset : pagedReadingOffset()) : nil
        let departingLastPage = departingOffset.map {
            $0 >= max(0, totalLength - 1)
        } ?? false
        let departingBook = book
        let departingStore = store
        let departingOffsetKey = offsetKey
        let departingLegacyKey = legacyKey
        loadToken = UUID()
        pageToken = UUID()
        paginationCancellation.cancel()
        searchToken = UUID()
        speech.onPlaybackStateChange = nil
        speech.onAudiblePositionChange = nil
        ReaderLiveActivityCommandRouter.shared.unregister(bookID: book.id.uuidString)
        // Save the exact last narrated position before stopping the audio engine.
        if let position = speech.readingUTF16Position {
            UserDefaults.standard.set(position, forKey: speechOffsetKey)
        }
        endReaderMedia()
        speech.stop()
        voicePreview.stop()
        spokenParagraph = nil
        // 立即写入 PDF 阅读位置，防止退出后很快重开时读到旧页码。
        if departingPDF != nil {
            UserDefaults.standard.set(departingPDFIndex, forKey: departingLegacyKey)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
            if let doc = departingPDF {
                let finalPage = max(0, doc.pageCount - 1)
                departingStore.recordProgress(
                    departingBook,
                    location: departingPDFIndex,
                    total: max(1, finalPage),
                    atEnd: doc.pageCount > 1 && departingPDFIndex == finalPage
                )
                UserDefaults.standard.set(departingPDFIndex, forKey: departingLegacyKey)
            } else if let offset = departingOffset {
                UserDefaults.standard.set(offset, forKey: departingOffsetKey)
                departingStore.recordProgress(
                    departingBook,
                    location: offset,
                    total: departingTotal,
                    atEnd: departingLastPage
                )
            }
        }
    }

    // MARK: - 顶部阅读导航：尺寸固定，只改变透明度，不触发 CoreText 重新分页。
    private var readerNavigationHeader: some View {
        ZStack {
            // 书名同时作为朗读开关；播放时蓝底白字，暂停时自然恢复。
            // 使用固定 44pt 触控高度，不改变导航栏与 CoreText 的排版空间。
            Button {
                toggleSpeech()
            } label: {
                Text(book.title)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .foregroundStyle(isNarrationPlaying ? Color.white : readingForeground)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isNarrationPlaying ? Color.blue : Color.clear)
                            .shadow(color: isNarrationPlaying ? Color.blue.opacity(0.24) : .clear,
                                    radius: isNarrationPlaying ? 7 : 0, y: 2)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .contentShape(Rectangle())
                    .padding(.horizontal, 94)
            }
            .buttonStyle(.plain)
            .disabled(isLoading || isPaginating || preparingPDFSpeech ||
                (book.fileType != "pdf" && pages.isEmpty &&
                 !(pageEffect == .scroll && !sourceText.isEmpty)))
            .accessibilityLabel(isNarrationPlaying ? "暂停朗读：\(book.title)" : "播放朗读：\(book.title)")
            .accessibilityHint("点击书名切换播放与暂停")
            .animation(reduceReaderMotion ? nil :
                .spring(response: 0.34, dampingFraction: 0.84), value: isNarrationPlaying)

            HStack(spacing: 0) {
                Button {
                    dismissReader()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 21, weight: .bold))
                        .foregroundStyle(readingForeground)
                        .frame(width: 44, height: 44, alignment: .center)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("返回藏书")

                Spacer(minLength: 0)

                Button {
                    withAnimation(reduceReaderMotion ? nil : .spring(response: 0.32, dampingFraction: 0.88)) {
                        showToolsMenu.toggle()
                    }
                } label: {
                    
                    VStack(spacing: 3.5) {
                        ForEach(0..<3, id: \.self) { _ in
                            Capsule()
                                .fill(readingForeground)
                                .frame(width: 21, height: 3.0)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("阅读功能")
                .accessibilityAddTraits(.isButton)
            }
            .padding(.leading, 8)
            .padding(.trailing, 16)
        }
        .frame(height: 50)
        .frame(maxWidth: .infinity)
        .background {
            readingHeaderBackground
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(readingHeaderDivider)
                        .frame(height: readingHeaderDividerHeight)
                }
        }
        .opacity(showControls && !isDirectoryScrubbing ? 1 : 0)
        .offset(y: showControls && !isDirectoryScrubbing ? 0 : -9)
        .allowsHitTesting(showControls && !isDirectoryScrubbing)
        .animation(reduceReaderMotion ? nil : .easeInOut(duration: 0.23), value: showControls)
    }

    // MARK: - 六个独立圆角功能模块：无外围大底板，与参考视频一致。
    private func readingToolsPopover(expanded: Bool) -> some View {
        VStack(spacing: 8) {
            directoryScrubEntry
                .modifier(ReaderMenuCardReveal(visible: expanded, index: 0, upward: false))

            // 预览始终紧贴「目录」下方，不在页面其他地方生成漂浮进度条。
            if isDirectoryScrubbing {
                directoryInlineChapterPreview
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else {
            popupRow(title: "在图书中搜索", symbol: "magnifyingglass") {
                searchQuery = ""
                searchResults = []
                openReaderTool(.search)
            }
            .modifier(ReaderMenuCardReveal(visible: expanded, index: 1, upward: false))
            popupRow(title: "主题与字体", symbol: "textformat.size") {
                openReaderTool(.themeFont)
            }
            .modifier(ReaderMenuCardReveal(visible: expanded, index: 2, upward: false))
            HStack(spacing: 8) {
                Menu {
                    ForEach(["男声", "女声"], id: \.self) { group in
                        Section(group) {
                            ForEach(MicrosoftVoices.all.filter { $0.group == group }) { voice in
                                Button {
                                    selectAndPreviewVoice(voice.id)
                                } label: {
                                    if voiceID == voice.id {
                                        Label(voice.name, systemImage: "checkmark")
                                    } else {
                                        Text(voice.name)
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        openAzureSettings()
                    } label: {
                        Label("Azure 与试听缓存设置", systemImage: "key")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(voiceTitle)
                            .lineLimit(1)
                            .minimumScaleFactor(0.78)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ReaderToolPressStyle())
                .frame(maxWidth: .infinity)
                .readerToolTile()
                .modifier(ReaderMenuCardReveal(visible: expanded, index: 3, upward: false))
                .accessibilityLabel("音色：\(voiceTitle)")

                Menu {
                    ForEach(speeds, id: \.self) { speed in
                        Button {
                            guard speechRate != speed else { return }
                            speechRate = speed
                            speech.changeRateLive(
                                rate: systemSpeechRate(speed), voiceID: voiceID)
                        } label: {
                            if speechRate == speed {
                                Label(speedTitle(speed), systemImage: "checkmark")
                            } else {
                                Text(speedTitle(speed))
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(speedTitle(speechRate))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ReaderToolPressStyle())
                .frame(maxWidth: .infinity)
                .readerToolTile()
                .modifier(ReaderMenuCardReveal(visible: expanded, index: 4, upward: false))
                .accessibilityLabel("朗读速度：\(speedTitle(speechRate))")

                Button {
                    toggleBookmark()
                } label: {
                    Image(systemName: currentBookmark == nil ? "bookmark" : "bookmark.fill")
                        .font(.system(size: 23, weight: .semibold))
                        .foregroundStyle(currentBookmark == nil ? Color.primary : Color.red)
                        .frame(width: 54, height: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ReaderToolPressStyle())
                .readerToolTile()
                .modifier(ReaderMenuCardReveal(visible: expanded, index: 5, upward: false))
                .accessibilityLabel(currentBookmark == nil ? "添加书签" : "删除本页书签")
            }
            } // 拖动时下方搜索、主题、音色、速度与书签均不显示。
        }
        // 外围背景、边框、箭头全部移除，每张卡片都是独立模块。
        .frame(width: 286)
        .accessibilityElement(children: .contain)
    }

    // MARK: - Apple Books 风格目录进度条（无分页/文件 IO 的拖动预览）
    private var isVirtualScrollScrub: Bool {
        pdfDocument == nil && pageEffect == .scroll && !sourceText.isEmpty
    }

    private var scrubPageCount: Int {
        if let doc = pdfDocument { return max(0, doc.pageCount) }
        if isVirtualScrollScrub { return totalLength > 0 ? 1001 : 0 }
        return pages.count
    }

    // 进度显示与原菜单共用一张卡片：闲置时反映真实阅读位置，
    // 拖动期间根据目标页实时更新，但绝不在拖动时保存书籍进度。
    private func scrubPercent(for target: Int) -> Int {
        if let doc = pdfDocument {
            return doc.pageCount > 1
                ? Int((Double(target) / Double(doc.pageCount - 1) * 100).rounded())
                : percentRead
        }
        if isVirtualScrollScrub { return min(100, max(0, target / 10)) }
        guard pages.indices.contains(target) else { return percentRead }
        return min(100, max(0, Int((Double(pages[target].offset) /
                                   Double(max(1, totalLength)) * 100).rounded())))
    }

    // 目录栏使用中性色整卡填充，不使用系统强调蓝色；颜色跟随应用最终主题。
    // 深色：浅灰填充 + 深色文字；浅色：深灰填充 + 白色文字。
    private var directoryProgressTrackColor: Color {
        effectiveDark
            ? Color(red: 0.19, green: 0.20, blue: 0.22)  // 深色卡片底色
            : Color(red: 0.85, green: 0.865, blue: 0.89) // 浅色卡片底色，增强与白色页面的区分
    }

    private var directoryProgressFillColor: Color {
        effectiveDark
            ? Color(red: 0.82, green: 0.82, blue: 0.84)  // 接近 #D1D1D6
            : Color(red: 0.35, green: 0.36, blue: 0.38)  // 中性深灰
    }

    private var directoryProgressBaseTextColor: Color {
        effectiveDark ? .white : .black
    }

    private func directoryScrubLabel(percentage: Int, foreground: Color) -> some View {
        HStack(spacing: 12) {
            Text("目录 · \(percentage)%")
                .lineLimit(1)
                .contentTransition(.numericText())
            Spacer(minLength: 8)
            Image(systemName: "list.bullet")
                .font(.system(size: 21, weight: .semibold))
                .frame(width: 26)
        }
        .font(.system(size: 17, weight: .semibold))
        .foregroundStyle(foreground)
        .padding(.horizontal, 15)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var directoryScrubEntry: some View {
        let pageCount = scrubPageCount
        let realPage = min(max(0, isVirtualScrollScrub
            ? Int(Double(visibleScrollOffset) / Double(max(1, totalLength)) * 1000)
            : (pdfDocument == nil ? pageIndex : pdfPageIndex)), max(0, pageCount - 1))
        let displayedPage = isDirectoryScrubbing ? scrubTargetPage : realPage
        let percentage = isDirectoryScrubbing ? scrubPercent(for: displayedPage) : percentRead
        let ratio = CGFloat(min(100, max(0, percentage))) / 100
        let originRatio = CGFloat(scrubPercent(for: scrubStartingPage)) / 100

        return GeometryReader { geo in
            let width = max(0, geo.size.width - 30)
            let fill = width * ratio
            let originX = width * originRatio
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(directoryProgressTrackColor)
                directoryScrubLabel(percentage: percentage,
                                    foreground: directoryProgressBaseTextColor)
                    .padding(.bottom, 12)
                Capsule()
                    .fill(directoryProgressBaseTextColor.opacity(effectiveDark ? 0.25 : 0.17))
                    .frame(width: width, height: 6)
                    .padding(.leading, 15)
                    .padding(.bottom, 9)
                if fill > 0 {
                    Capsule()
                        .fill(directoryProgressFillColor)
                        .frame(width: max(5, fill), height: 6)
                        .padding(.leading, 15)
                        .padding(.bottom, 9)
                }
                if isDirectoryScrubbing {
                    Capsule()
                        .fill(directoryProgressBaseTextColor)
                        .frame(width: 2.5, height: 16)
                        .offset(x: min(max(15, 15 + originX), max(15, geo.size.width - 16)), y: -4)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .shadow(color: Color(uiColor: ReaderMenuPalette.shadow), radius: 7, y: 3)
            .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .frame(height: 66)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    guard scrubPageCount > 1, !isLoading, !isPaginating else { return }
                    if !isDirectoryScrubbing {
                        guard abs(drag.translation.width) >= 9,
                              abs(drag.translation.width) >= abs(drag.translation.height) * 0.7 else { return }
                        beginDirectoryScrubbing()
                    }
                    updateDirectoryScrubbing(translationX: drag.translation.width,
                                             translationY: drag.translation.height)
                }
                .onEnded { drag in
                    if isDirectoryScrubbing {
                        finishDirectoryScrubbing()
                    } else if abs(drag.translation.width) < 9,
                              abs(drag.translation.height) < 9,
                              !isLoading && !isPaginating {
                        openReaderTool(.contents)
                    }
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("目录，\(percentage)%")
        .accessibilityHint("轻点打开目录，左右拖动进度条快速定位并实时预览章节")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { openReaderTool(.contents) }
    }

    // 紧邻目录卡片的章节预览：只更新文字，不重新进行正文分页或音频请求。
    private var directoryInlineChapterPreview: some View {
        VStack(spacing: 5) {
            Text(scrubPreviewTitle)
                .font(.system(size: 17, weight: .bold))
                .lineLimit(2)
                .minimumScaleFactor(0.76)
                .multilineTextAlignment(.center)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity)
            Text(isVirtualScrollScrub ? "\(scrubPercent(for: scrubTargetPage))%"
                 : "第 \(scrubTargetPage + 1) 页 · \(scrubPercent(for: scrubTargetPage))%")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 74)
        .readerToolTile()
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("预览章节：\(scrubPreviewTitle)，第 \(scrubTargetPage + 1) 页")
    }

    private func beginDirectoryScrubbing() {
        let maxPage = max(0, scrubPageCount - 1)
        guard maxPage > 0 else { return }
        scrubStartingPage = min(max(0, isVirtualScrollScrub
            ? Int(Double(visibleScrollOffset) / Double(max(1, totalLength)) * 1000)
            : (pdfDocument == nil ? pageIndex : pdfPageIndex)), maxPage)
        scrubTargetPage = scrubStartingPage
        scrubRenderedPage = scrubStartingPage
        scrubLastRenderUptime = 0
        scrubFractionalPage = CGFloat(scrubStartingPage)
        scrubPreviousTranslationX = 0

        if let doc = pdfDocument {
            var stops: [ReaderScrubStop] = []
            func collect(_ outline: PDFOutline) {
                for index in 0..<outline.numberOfChildren {
                    guard let child = outline.child(at: index) else { continue }
                    if let page = child.destination?.page,
                       let title = child.label, !title.isEmpty {
                        stops.append(ReaderScrubStop(position: doc.index(for: page), title: title))
                    }
                    collect(child)
                }
            }
            if let root = doc.outlineRoot { collect(root) }
            scrubChapterStops = stops.sorted { $0.position < $1.position }
        } else {
            scrubChapterStops = displayedChapters.map { chapter in
                let position = chapter.offset >= 0 ? chapter.offset :
                    (pages.indices.contains(chapter.location) ? pages[chapter.location].offset : 0)
                return ReaderScrubStop(position: position, title: chapter.title)
            }.sorted { $0.position < $1.position }
        }
        scrubPreviewTitle = chapterForScrub(page: scrubStartingPage)
        withAnimation(reduceReaderMotion ? nil : .easeOut(duration: 0.16)) {
            isDirectoryScrubbing = true
        }
    }

    private func updateDirectoryScrubbing(translationX: CGFloat, translationY: CGFloat) {
        guard isDirectoryScrubbing, scrubPageCount > 1 else { return }
        let maxPage = scrubPageCount - 1
        // 按增量累积，不因手指向下移动改变精细度而让预览位置突然跳跃。
        let dx = translationX - scrubPreviousTranslationX
        scrubPreviousTranslationX = translationX
        let verticalDistance = abs(translationY)
        let precision: CGFloat = verticalDistance > 90 ? 0.10 :
                                 (verticalDistance > 45 ? 0.35 : 1.0)
        // 有效水平长度与轨道一致；仅修改临时页索引，绝不在手势期间排版。
        let screenWidth = UIScreen.main.bounds.width
        let trackTravel = max(180, min(screenWidth - 64, 450) - 36)
        scrubFractionalPage = min(CGFloat(maxPage), max(0,
            scrubFractionalPage + dx / trackTravel * CGFloat(maxPage) * precision))
        let bounded = Int(scrubFractionalPage.rounded())
        guard bounded != scrubTargetPage else { return }
        scrubTargetPage = bounded
        // 进度条和章节标签跟手（可每帧更新）；真正绘制正文以约 24fps 节流，
        // PDF 以约 12fps 更新，避免快速穿越上千页时频繁重建重型页面。
        let uptime = ProcessInfo.processInfo.systemUptime
        let interval = pdfDocument == nil ? (1.0 / 24.0) : (1.0 / 12.0)
        if uptime - scrubLastRenderUptime >= interval {
            scrubRenderedPage = bounded
            scrubLastRenderUptime = uptime
        }
        let title = chapterForScrub(page: bounded)
        if title != scrubPreviewTitle {
            scrubPreviewTitle = title
        }
    }

    private func chapterForScrub(page index: Int) -> String {
        guard !scrubChapterStops.isEmpty else { return book.title }
        let position: Int
        if pdfDocument != nil { position = index }
        else if isVirtualScrollScrub {
            position = min(max(0, totalLength - 1), Int(Double(index) / 1000 * Double(totalLength)))
        }
        else { position = pages.indices.contains(index) ? pages[index].offset : 0 }
        // 已排序的章节起点二分查找。几千个章节也不会卡顿。
        var low = 0
        var high = scrubChapterStops.count
        while low < high {
            let mid = (low + high) / 2
            if scrubChapterStops[mid].position <= position { low = mid + 1 }
            else { high = mid }
        }
        return low > 0 ? scrubChapterStops[low - 1].title : book.title
    }

    private func finishDirectoryScrubbing() {
        let target = scrubTargetPage
        // 与录屏一致：预览期间不修改真实页；手指松开后一口气准确落到目标页。
        // 先落实跳页，再让预览层淡出，避免出现旧页闪现。
        if pdfDocument != nil {
            goTo(target)
        } else if isVirtualScrollScrub {
            goToTextOffset(min(max(0, totalLength - 1), Int(Double(target) / 1000 * Double(totalLength))))
        } else if pages.indices.contains(target) {
            goToTextOffset(pages[target].offset)
        }
        scrubRenderedPage = target
        withAnimation(reduceReaderMotion ? nil : .easeOut(duration: 0.20)) {
            isDirectoryScrubbing = false
        }
        scrubChapterStops = []
        // 录屏里松手后功能卡片会恢复；保持菜单打开供继续操作。
        // 跳页入口不主动关闭原菜单。
        showToolsMenu = true
    }

    private func popupRow(title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            HStack(spacing: 12) {
                Text(title)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: symbol)
                    .font(.system(size: 21, weight: .semibold))
                    .frame(width: 26, alignment: .center)
            }
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 15)
            .frame(height: 54)
            .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .buttonStyle(ReaderToolPressStyle())
        .readerToolTile()
    }

    private func openReaderTool(_ tool: ReaderTool) {
        pendingTool = tool
        showToolsMenu = false
    }

    private func refreshSharedEPUBBookmarks() {
        guard let doc = epubDocumentForLocator, let digest = epubFileDigest else { return }
        let mapper = ReaderEPUBLocatorMapper(document: doc, digest: digest)
        bookmarks = Array(Set(ReaderEPUBBookmarkStore.list(digest: digest)
            .compactMap { mapper.resolve($0)?.offset })).sorted()
        UserDefaults.standard.set(bookmarks, forKey: bookmarkKey)
    }

    private func saveSharedEPUBBookmarks() {
        guard let doc = epubDocumentForLocator, let digest = epubFileDigest else { return }
        let mapper = ReaderEPUBLocatorMapper(document: doc, digest: digest)
        // 仍保存旧的 DOM 锚点（例如由 Mac 原书阅读器创建的书签）。
        // CoreText 页面内删改书签时，未变化的位置不应丢失 DOM 信息。
        let prior = ReaderEPUBBookmarkStore.list(digest: digest)
        let previousByOffset = Dictionary(prior.compactMap { locator -> (Int, ReaderEPUBLocator)? in
            guard let resolved = mapper.resolve(locator) else { return nil }
            return (resolved.offset, locator)
        }, uniquingKeysWith: { old, _ in old })
        ReaderEPUBBookmarkStore.replace(digest: digest, with: bookmarks.map { offset in
            previousByOffset[offset] ?? mapper.locator(at: offset)
        })
    }

    private func toggleBookmark() {
        guard !isLoading, !isPaginating else { return }
        if let existing = currentBookmark {
            bookmarks.removeAll { $0 == existing }
        } else {
            bookmarks.append(currentLocation)
            bookmarks = Array(Set(bookmarks)).sorted()
        }
        UserDefaults.standard.set(bookmarks, forKey: bookmarkKey)
        // 书签按整页判断，但存储可能在页内任意文字位置。
        // 使用完整集合覆盖，以免删除页内书签时误新增一个页首书签。
        if book.fileType == "epub" { saveSharedEPUBBookmarks() }
    }

    private func toggleControls() {
        // 背景点按同时控制播放键/导航栏，但不改变阅读内容的任何约束。
        // 若工具菜单已打开，则先关闭菜单，不误触阅读控件。
        if showToolsMenu {
            withAnimation(reduceReaderMotion ? nil : .easeOut(duration: 0.20)) {
                showToolsMenu = false
            }
            return
        }
        withAnimation(reduceReaderMotion ? nil : .easeInOut(duration: 0.23)) {
            showControls.toggle()
        }
    }

    private func updatePageSize(_ size: CGSize) {
        let newSize = CGSize(width: max(140, size.width - readingSideInset * 2),
                             height: max(150, size.height - 63))
        guard abs(newSize.width - pageSize.width) > 3 ||
              abs(newSize.height - pageSize.height) > 3 else { return }
        pageSize = newSize
        requestPagination()
    }

    private func pageIndex(at offset: Int, in newPages: [ReadingPage]) -> Int {
        ReaderNavigationResolver.pageIndex(at: offset, in: newPages)
    }

    private func requestPagination() {
        guard book.fileType != "pdf", !sourceText.isEmpty else { return }
        if pageEffect == .scroll {
            paginationCancellation.cancel()
            pageToken = UUID()
            isPaginating = false
            totalLength = (sourceText as NSString).length
            return
        }
        guard pageSize.width > 0, pageSize.height > 0 else { return }
        speechJumpToken = UUID()
        paginationCancellation.cancel()
        let cancellation = ReaderPaginationCancellation()
        paginationCancellation = cancellation
        let token = UUID()
        pageToken = token
        isPaginating = true
        let text = sourceText
        let size = CGFloat(min(32, max(12, fontSize)))
        let canvasSize = pageSize
        let dark = effectiveDark
        let layoutHeadings = epubHeadings
        let layoutStyles = epubStyles
        let layoutBreaks = epubPageBreaks
        let cacheURL = ReaderLayoutCache.url(for: book.id, size: size,
            width: canvasSize.width, height: canvasSize.height)
        let allowEarlyPreview = pages.isEmpty
        // 字体/屏幕变化时用“原文字符偏移”恢复阅读位置。
        let savedOffset: Int = (pageEffect == .scroll ? scrollReadingOffset : nil)
            ?? tocAnchorOffset
            ?? (pages.indices.contains(pageIndex)
                ? (pageIndex == pages.count - 1 ? max(0, totalLength - 1) : pages[pageIndex].offset)
                : UserDefaults.standard.integer(forKey: offsetKey))
        if pageEffect == .scroll { scrollReadingOffset = savedOffset }

        // 连续拖动字号滑块时合并多次请求，避免并发排版抢占 CPU。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            guard self.pageToken == token else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                guard !cancellation.isCancelled else { return }
                let contentDigest = ReaderLayoutCache.digest(text)
                let savedCache = (try? Data(contentsOf: cacheURL)).flatMap {
                    try? JSONDecoder().decode(ReaderLayoutCache.self, from: $0)
                }
                let usableCache = savedCache?.valid(size: size, width: canvasSize.width,
                    height: canvasSize.height, text: text, digest: contentDigest) == true
                    ? savedCache : nil
                let result = ReaderPaginator.paginate(text: text, size: size,
                    width: canvasSize.width, height: canvasSize.height, dark: dark,
                    cachedLayout: usableCache,
                    earlyLocation: allowEarlyPreview ? savedOffset : nil,
                    onEarlyPages: allowEarlyPreview ? { preview in
                        DispatchQueue.main.async {
                            guard self.pageToken == token, self.pages.isEmpty else { return }
                            self.pages = preview
                            self.pageIndex = self.pageIndex(at: savedOffset, in: preview)
                            self.paginationGeneration = UUID()
                            self.totalLength = (text as NSString).length
                            self.isLoading = false
                            // isPaginating stays true until TOC and all pages are ready.
                        }
                    } : nil, structuredHeadings: layoutHeadings,
                    styledRanges: layoutStyles, sectionBreaks: layoutBreaks,
                    publisherLayout: true,
                    shouldCancel: { cancellation.isCancelled })
                guard !cancellation.isCancelled else { return }
                guard !result.pages.isEmpty else {
                    DispatchQueue.main.async {
                        guard self.pageToken == token else { return }
                        self.isLoading = false
                        self.isPaginating = false
                        self.presentError("CoreText 无法生成阅读页面，请尝试调整字号或重新导入书籍。")
                    }
                    return
                }
                if usableCache == nil {
                    let layout = ReaderLayoutCache(
                        width: Int(canvasSize.width.rounded()),
                        height: Int(canvasSize.height.rounded()),
                        fontTenths: Int((size * 10).rounded()),
                        utf16Length: (text as NSString).length,
                        contentDigest: contentDigest,
                        pageStarts: result.pages.map(\.offset),
                        pageHeights: result.pages.map { Double($0.renderHeight) }
                    )
                    if let encoded = try? JSONEncoder().encode(layout) {
                        try? encoded.write(to: cacheURL, options: .atomic)
                        ReaderLayoutCache.pruneCaches(for: self.book.id, keeping: cacheURL)
                    }
                }
                DispatchQueue.main.async {
                    guard self.pageToken == token, !cancellation.isCancelled else { return }
                    self.pages = result.pages
                    self.paginationGeneration = UUID()
                    self.chapters = result.chapters
                    self.totalLength = result.totalLength
                    // A user may scroll while slow background CoreText indexing
                    // is still running. Never overwrite their newer viewport
                    // with the offset captured at pagination start.
                    // A mode switch may occur before pagination finishes.
                    // Use the latest shared location, not an old captured page.
                    let restoredOffset = self.scrollReadingOffset
                        ?? self.tocAnchorOffset ?? savedOffset
                    let repaginatedIndex = self.pageIndex(at: restoredOffset, in: result.pages)
                    if repaginatedIndex != self.pageIndex {
                        // Reflow is NOT a manual seek and must not restart Azure playback.
                        self.speechDrivenPageIndex = repaginatedIndex
                    }
                    self.pageIndex = repaginatedIndex
                    if self.pageEffect == .scroll {
                        // Never issue a second jump from late CoreText indexing.
                        self.scrollReadingOffset = restoredOffset
                    }
                    self.isPaginating = false
                    self.isLoading = false
                    self.saveProgress()
                    print("【Reader】分页完成：\(result.pages.count) 页，字号 \(Int(size))")
                }
            }
        }
    }

    private func readerEdgePageButton(_ direction: Int) -> some View {
        Button { turnPageFromEdge(direction) } label: {
            Color.clear
                .frame(width: 24)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(direction < 0 ? "上一页" : "下一页")
        .accessibilityIdentifier(direction < 0 ? "readerPreviousPageEdge" : "readerNextPageEdge")
    }

    private func turnPageFromEdge(_ direction: Int) {
        if let document = pdfDocument {
            let target = min(max(0, pdfPageIndex + direction), max(0, document.pageCount - 1))
            guard target != pdfPageIndex else { return }
            pdfPageIndex = target
            pdfJump = ReaderPDFJump(pageIndex: target)
            saveProgress()
        } else if pageEffect == .scroll {
            guard !sourceText.isEmpty else { return }
            scrollJump = ReaderScrollJump(pageIndex: pageIndex, viewportDirection: direction)
        } else {
            turnPage(direction)
        }
    }

    private func turnPage(_ direction: Int) {
        guard pages.indices.contains(pageIndex) else { return }
        let candidate = min(max(0, pageIndex + direction), pages.count - 1)
        guard candidate != pageIndex else { return }
        if pageEffect == .fade {
            withAnimation(.easeInOut(duration: 0.22)) {
                pageIndex = candidate
            }
        } else {
            pageIndex = candidate
        }
        saveProgress()
    }

    private func saveEPUBLocator(_ offset: Int) {
        guard book.fileType == "epub", let doc = epubDocumentForLocator,
              let digest = epubFileDigest, !doc.spineRanges.isEmpty else { return }
        let mapper = ReaderEPUBLocatorMapper(document: doc, digest: digest)
        // iOS 的 CoreText 以 EPUBParser.text 的 UTF-16 坐标为准，不让旧 WebKit DOM
        // 锚点覆盖当前已确认的翻页位置（macOS 仍可读取新的正文锚点）。
        ReaderEPUBLocationStore.save(mapper.locator(at: offset))
    }

    private func saveProgress() {
        if let doc = pdfDocument {
            let last = doc.pageCount > 1 && pdfPageIndex == doc.pageCount - 1
            store.recordProgress(book, location: pdfPageIndex,
                total: max(1, doc.pageCount - 1), atEnd: last)
            UserDefaults.standard.set(pdfPageIndex, forKey: legacyKey)
        } else if pageEffect == .scroll && !sourceText.isEmpty {
            let offset = visibleScrollOffset
            UserDefaults.standard.set(offset, forKey: offsetKey)
            saveEPUBLocator(offset)
            store.recordProgress(book, location: offset,
                total: max(totalLength, (sourceText as NSString).length),
                atEnd: offset >= max(0, (sourceText as NSString).length - 1))
        } else if pages.indices.contains(pageIndex) {
            let offset = pagedReadingOffset()
            UserDefaults.standard.set(offset, forKey: offsetKey)
            saveEPUBLocator(offset)
            store.recordProgress(book, location: offset, total: totalLength,
                atEnd: ReaderNavigationResolver.isCompletedPage(index: pageIndex, count: pages.count, isPaginating: isPaginating))
        }
    }

    // MARK: - 目录
    private var activeChapterID: Int? {
        guard !displayedChapters.isEmpty else { return nil }
        if pdfDocument == nil && pageEffect == .scroll {
            return scrollChapter(at: visibleScrollOffset)?.id
        }
        let currentOffset: Int
        if let manual = tocAnchorOffset, pages.indices.contains(pageIndex),
           pageIndex(at: manual, in: pages) == pageIndex {
            currentOffset = manual
        } else if let spoken = speech.readingUTF16Position, speech.isActive {
            currentOffset = spoken
        } else if pages.indices.contains(pageIndex) {
            // 退出重开时优先读取已持久化的精确目录跳转坐标。
            let remembered = UserDefaults.standard.integer(forKey: offsetKey)
            currentOffset = pageIndex(at: remembered, in: pages) == pageIndex
                ? remembered : pages[pageIndex].offset
        } else { currentOffset = 0 }
        return chapters.last(where: { ($0.offset >= 0 ? $0.offset :
                         (pages.indices.contains($0.location) ? pages[$0.location].offset : 0))
                         <= currentOffset })?.id
    }

    private var contentsSheet: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("查看", selection: $contentsTab) {
                    Text("目录").tag(0)
                    Text("书签").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 18)
                .padding(.top, 12)

                ScrollViewReader { tocScroll in
                List {
                    if contentsTab == 1 {
                        if bookmarks.isEmpty {
                            Text("暂无书签，可在阅读菜单中添加")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(bookmarks.sorted(), id: \.self) { position in
                            Button {
                                if pdfDocument != nil { goTo(position) }
                                else { goToTextOffset(position) }
                            } label: {
                                HStack {
                                    Image(systemName: "bookmark.fill")
                                    Text(pdfDocument == nil
                                         ? "第 \(pageIndex(at: position, in: pages) + 1) 页"
                                         : "第 \(position + 1) 页")
                                        .font(.system(size: 14, weight: .medium))
                                    Spacer()
                                    Text(pdfDocument == nil
                                         ? "\(Int(Double(position) / Double(max(1, totalLength)) * 100))%"
                                         : "")
                                }
                                .foregroundStyle(.primary)
                            }
                        }
                        .onDelete { offsets in
                            let sorted = bookmarks.sorted()
                            let removed = Set(offsets.map { sorted[$0] })
                            bookmarks.removeAll { removed.contains($0) }
                            UserDefaults.standard.set(bookmarks, forKey: bookmarkKey)
                            saveSharedEPUBBookmarks()
                        }
                    } else if let doc = pdfDocument {
                        ForEach(0..<doc.pageCount, id: \.self) { index in
                        Button {
                            goTo(index)
                        } label: {
                            HStack {
                                Text("第 \(index + 1) 页")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(.primary)
                                Spacer()
                                if index == pdfPageIndex {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    } else {
                        ForEach(displayedChapters) { chapter in
                            Button {
                                goToChapter(chapter)
                            } label: {
                                HStack {
                                    Text(chapter.title)
                                        // EPUB / TXT 使用相同字体，层级仅由左侧缩进区分。
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .padding(.leading, chapter.level == 0 ? 0 : 14)
                                    Spacer()
                                    if chapter.id == activeChapterID {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                            .id(chapter.id)
                        }
                    }
                }
                .font(.system(size: 14, weight: .medium))
                .onAppear {
                    // Capture the chapter at presentation time; speech playback
                    // must not override the user's visible scroll position.
                    let target = activeChapterID
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
                        if contentsTab == 0, let target {
                            tocScroll.scrollTo(target, anchor: .center)
                        }
                    }
                }
                .onChange(of: contentsTab) { _, tab in
                    if tab == 0, let target = activeChapterID {
                        DispatchQueue.main.async {
                            tocScroll.scrollTo(target, anchor: .center)
                        }
                    }
                }
                } // ScrollViewReader
            }
            .navigationTitle("目录 · \(percentRead)%")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { activeTool = nil }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func goToChapter(_ chapter: ReaderChapter) {
        // The continuous chapter index may already exist before the legacy
        // pagination compatibility index is ready. Navigate by document offset.
        if pdfDocument == nil, pageEffect == .scroll, chapter.offset >= 0 {
            goToTextOffset(chapter.offset)
            return
        }
        guard pdfDocument == nil, !pages.isEmpty else { goTo(chapter.location); return }
        let precise = ReaderNavigationResolver.chapterOffset(chapter, pages: pages, length: totalLength)
        let target = pageIndex(at: precise, in: pages)
        activeTool = nil
        tocAnchorOffset = precise
        UserDefaults.standard.set(precise, forKey: offsetKey)
        // 相同屏幕上可能有多个章节，不能仅因 pageIndex 没变就丢弃跳转。
        if target == pageIndex, speech.isActive {
            startTextSpeech(at: precise, startPaused: speech.isPaused)
        }
        pageIndex = target
        if pageEffect == .scroll {
            scrollReadingOffset = precise
            scrollJump = ReaderScrollJump(pageIndex: target, utf16Offset: precise)
        }
        saveProgress()
    }

    private func goToTextOffset(_ offset: Int) {
        guard !pages.isEmpty || (pageEffect == .scroll && !sourceText.isEmpty) ||
              (book.fileType == "epub" && !sourceText.isEmpty) else { return }
        let length = max(totalLength, (sourceText as NSString).length)
        let bounded = min(max(0, offset), max(0, length - 1))
        let target = pageIndex(at: bounded, in: pages)
        activeTool = nil
        tocAnchorOffset = bounded
        UserDefaults.standard.set(bounded, forKey: offsetKey)
        if pageEffect != .scroll && target == pageIndex && speech.isActive {
            startTextSpeech(at: bounded, startPaused: speech.isPaused)
        }
        pageIndex = target
        if pageEffect == .scroll {
            scrollReadingOffset = bounded
            scrollJump = ReaderScrollJump(pageIndex: target, utf16Offset: bounded)
        } else if pages.isEmpty {
            // 目录在首次分页结束前跳转：等后台分页结束后再精确恢复。
            scrollReadingOffset = bounded
        }
        saveProgress()
    }

    private func goTo(_ location: Int) {
        activeTool = nil
        tocAnchorOffset = nil
        if let doc = pdfDocument {
            let target = min(max(0, location), max(0, doc.pageCount - 1))
            pdfPageIndex = target
            pdfJump = ReaderPDFJump(pageIndex: target)
        } else if !pages.isEmpty {
            let target = min(max(0, location), pages.count - 1)
            if target == pageIndex, speech.isActive {
                startTextSpeech(at: pages[target].offset, startPaused: speech.isPaused)
            }
            pageIndex = target
            if pageEffect == .scroll {
                scrollJump = ReaderScrollJump(pageIndex: target)
                // The pageIndex observer handles the actual audio seek uniformly.
            }
        }
        saveProgress()
    }

    // MARK: - 书内搜索：逐处命中、UTF-16 精确跳转与高亮
    private var searchSheet: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField("输入关键词", text: $searchQuery)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.search)
                        .onSubmit(performSearch)
                        .onChange(of: searchQuery) { _, _ in scheduleSearch() }
                    Button("搜索", action: performSearch)
                        .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(14)
                if searching {
                    Spacer()
                    ProgressView("正在搜索...")
                    Spacer()
                } else if searchResults.isEmpty {
                    Spacer()
                    Text(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                         ? "输入查看匹配结果" : "没有找到匹配文字")
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    HStack {
                        Text("找到 \(searchResults.count) 处匹配\(searchResults.count == 250 ? "（最多显示 250 处）" : "")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    List(searchResults) { result in
                        Button {
                            goToSearchResult(result)
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                Text(searchChapterName(for: result))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                result.highlightedExcerpt
                                    .font(.system(size: 15))
                                    .lineLimit(4)
                                    .foregroundStyle(.primary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("在图书中搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        searchToken = UUID()
                        activeTool = nil
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func searchChapterName(for result: ReaderSearchResult) -> String {
        if pdfDocument != nil {
            return pdfChapterStopsCache.last(where: { $0.page <= result.location })?.title
                ?? "未识别章节"
        }
        guard let offset = result.utf16Offset else { return "未识别章节" }
        return ReaderTextTools.chapterTitle(
            atUTF16Offset: offset, chapters: displayedChapters,
            pageStarts: pages.map(\.offset)
        ) ?? "未识别章节"
    }

    private func scheduleSearch() {
        let token = UUID()
        searchToken = token
        searchResults = []
        guard !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            searching = false
            return
        }
        searching = true
        // 输入连续变化时旧任务无权回写，减少频繁触发完整书籍扫描。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
            guard self.searchToken == token, self.activeTool == .search else { return }
            self.performSearch()
        }
    }

    private func goToSearchResult(_ result: ReaderSearchResult) {
        searchToken = UUID() // 取消尚未完成的后台结果回写
        if pdfDocument != nil {
            activeTool = nil
            let page = min(max(0, result.location), max(0, (pdfDocument?.pageCount ?? 1) - 1))
            pdfPageIndex = page
            pdfJump = ReaderPDFJump(pageIndex: page)
            pdfSearchJump = ReaderPDFSearchJump(pageIndex: page,
                characterOffset: result.pageMatchOffset, matchLength: result.matchLength)
            saveProgress()
        } else if let position = result.utf16Offset {
            // Commit selection before publishing jumpID, so TextKit can apply
            // the correct range even when SwiftUI delivers two update passes.
            searchMatchRange = NSRange(location: position, length: result.matchLength)
            goToTextOffset(position)
        }
    }

    private func performSearch() {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            searchResults = []
            searching = false
            return
        }
        let token = UUID()
        searchToken = token
        searching = true
        let text = sourceText
        let pageStarts = pageEffect == .scroll && pages.isEmpty ? [0] : pages.map(\.offset)
        let url = fileURL
        let isPDF = pdfDocument != nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let hits = isPDF
                    ? try ReaderTextTools.searchPDF(at: url, term: query)
                    : ReaderTextTools.searchText(text, pageStarts: pageStarts, term: query)
                DispatchQueue.main.async {
                    guard self.searchToken == token, self.activeTool == .search else { return }
                    self.searchResults = hits
                    self.searching = false
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.searchToken == token, self.activeTool == .search else { return }
                    self.searching = false
                    self.presentError(error.localizedDescription)
                }
            }
        }
    }

    // MARK: - 主题与字体：主题、字号和阅读效果
    private var themeFontSheet: some View {
        ReaderAppearanceSettingsView(theme: $theme, pageEffectRaw: $pageEffectRaw,
            fontSize: $fontSize, fileType: book.fileType,
            isVeryLargeTXT: isVeryLargeTXT, effectiveDark: effectiveDark)
    }

    private func speedTitle(_ speed: Double) -> String {
        String(format: "%.1f×", speed)
    }

    // 微软 Speech SDK 使用 SSML prosody 调整朗读速度。
    private func systemSpeechRate(_ speed: Double) -> Float {
        Float(min(1.5, max(1.0, speed)))
    }

    private func openAzureSettings() {
        voicePreview.refreshCacheStatus()
        showToolsMenu = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            showAzureSettings = true
        }
    }

    private var azureSettingsSheet: some View {
        ReaderAzureSettingsView(speech: speech, voicePreview: voicePreview,
                               speechRate: speechRate, voiceID: voiceID)
    }

    // 只有正文正在播放时切换音色不插播试听。正文已暂停时仍可试听：
    // 先保留朗读位置、使旧音色的 PCM 缓冲失效，再播放新音色试听。
    // 这样试听结束后不会自动恢复正文；再次点击书名时从原位置使用新音色续读。
    private func selectAndPreviewVoice(_ identifier: String) {
        guard MicrosoftVoices.isSupported(identifier) else { return }
        voicePreview.stop()
        voiceID = identifier
        guard AzureSpeechKeychain.load() != nil else {
            openAzureSettings()
            return
        }

        let wasReadingAloud = speech.isActive && !speech.isPaused
        if speech.isActive {
            // 正在播放：立即换音色，不播放试听。
            // 已暂停：保持暂停与当前文字位置，切换待续播的音色。
            speech.switchVoiceWhileSpeaking(rate: systemSpeechRate(speechRate),
                                             voiceID: identifier)
        } else {
            applySpeechPreferences()
        }

        // 空闲或暂停时选择音色，均应能够听到独立试听。
        guard !wasReadingAloud else { return }
        voicePreview.play(voiceID: identifier, onFinished: {})
    }

    private func applySpeechPreferences() {
        speech.updatePreferences(rate: systemSpeechRate(speechRate), voiceID: voiceID)
    }

    private func loadBook() {
        let token = UUID()
        loadToken = token
        isLoading = true
        isPaginating = false
        pageToken = UUID()
        paginationCancellation.cancel()
        sourceText = ""
        indexedSpeechText = ""
        totalLength = 0
        spokenParagraph = nil
        epubDocumentForLocator = nil
        epubFileDigest = nil
        pages = []
        pageIndex = 0
        paginationGeneration = UUID()
        chapters = []
        continuousChapters = []
        epubHeadings = []
        epubStyles = []
        epubPageBreaks = []
        tocAnchorOffset = nil
        scrollReadingOffset = nil
        scrollJump = nil
        pdfDocument = nil
        pdfChapterStopsCache = []
        pdfSpeechChunks = []
        pdfSpeechPageIndices = []
        speechTextPieces = []
        speechPieceOffsets = []
        let url = fileURL
        let cache = cacheURL
        let type = book.fileType
        print("【Reader】开始打开：\(book.title)，格式：\(type)")

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                if type == "pdf" {
                    guard let doc = PDFDocument(url: url) else { throw ReaderError.invalidPDF }
                    DispatchQueue.main.async {
                        guard self.loadToken == token else { return }
                        let saved = UserDefaults.standard.integer(forKey: self.legacyKey)
                        self.pdfPageIndex = min(max(0, saved), max(0, doc.pageCount - 1))
                        self.pdfDocument = doc
                        self.pdfChapterStopsCache = self.pdfChapterStops(in: doc)
                        self.pdfJump = ReaderPDFJump(pageIndex: self.pdfPageIndex)
                        self.isLoading = false
                        self.store.markStarted(self.book)
                        print("【Reader】PDF 已打开，共 \(doc.pageCount) 页")
                    }
                } else {
                    let input: String
                    var structured: [EPUBParser.Heading] = []
                    var publisherStyles: [EPUBParser.StyleRange] = []
                    var publisherBreaks: [Int] = []
                    var locatorDocument: EPUBParser.Document?
                    var locatorDigest: String?
                    if type == "txt" {
                        input = try TextEncodingDetector.read(url)
                    } else if type == "epub" {
                        // 升级缓存：不能继续使用旧版把 toc.xhtml 混入正文的 .cache.txt。
                        // 连同 EPUB 出版方章节偏移一起持久化，下一次打开无需重新拆包。
                        let structuredCache = cache.appendingPathExtension("structured-v9.json")
                        let stampURL = structuredCache.appendingPathExtension("source-stamp.json")
                        let sourceStamp = try ReaderEPUBSourceStamp.read(from: url)
                        let savedStamp = (try? Data(contentsOf: stampURL)).flatMap {
                            try? JSONDecoder().decode(ReaderEPUBSourceStamp.self, from: $0)
                        }
                        let epub: EPUBParser.Document
                        if savedStamp == sourceStamp,
                           let raw = try? Data(contentsOf: structuredCache, options: .mappedIfSafe),
                           let ready = try? JSONDecoder().decode(EPUBParser.Document.self, from: raw),
                           !ready.text.isEmpty && !ready.spineRanges.isEmpty {
                            epub = ready
                        } else {
                            epub = try EPUBParser.readDocument(from: url)
                            // 此处只解析和迁移位置；缓存快照写入交由低优先级后台队列，
                            // 避免 JSON 编码/落盘延迟首屏 CoreText 排版。
                            // 首次转换旧版缓存的阅读位置；匹配旧光标附近的原句，
                            // 避免删除内嵌目录页后按旧字符序号恢复到错误位置。
                            // v9 保留此前遗漏的图注等可见文字；优先从最近的旧缓存迁移位置。
                            let oldV8 = cache.appendingPathExtension("structured-v8.json")
                            let oldV7 = cache.appendingPathExtension("structured-v7.json")
                            let oldV6 = cache.appendingPathExtension("structured-v6.json")
                            let oldV5 = cache.appendingPathExtension("structured-v5.json")
                            let oldV4 = cache.appendingPathExtension("structured-v4.json")
                            let oldV3 = cache.appendingPathExtension("structured-v3.json")
                            let oldV2 = cache.appendingPathExtension("structured-v2.json")
                            func cachedText(_ url: URL) -> String? {
                                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                                return (try? JSONDecoder().decode(EPUBParser.Document.self, from: data))?.text
                                    ?? ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["text"] as? String
                            }
                            // 没有旧阅读记录时，跳过对多代大型旧缓存的解码，省去明显的启动开销。
                            let defaults = UserDefaults.standard
                            let needsLegacyLocation = defaults.object(forKey: self.offsetKey) != nil
                                || defaults.object(forKey: self.speechOffsetKey) != nil
                            let previousText: String? = needsLegacyLocation
                                ? (cachedText(oldV8) ?? cachedText(oldV7) ?? cachedText(oldV6) ?? cachedText(oldV5) ?? cachedText(oldV4)
                                   ?? cachedText(oldV3) ?? cachedText(oldV2)
                                   ?? (try? String(contentsOf: cache, encoding: .utf8)))
                                : nil
                            if let old = previousText, !old.isEmpty {
                                let oldText = ReaderPaginator.normalize(old)
                                let oldLength = (oldText as NSString).length
                                let newLength = (epub.text as NSString).length
                                let defaults = UserDefaults.standard
                                if oldLength > 0, newLength > 0, oldText != epub.text {
                                    let oldNS = oldText as NSString
                                    // 正文位置和朗读上次位置都需要迁移；只转换存储坐标，
                                    // 不修改已经稳定的 Microsoft Speech SDK 播放器。
                                    for key in [self.offsetKey, self.speechOffsetKey] {
                                        guard let saved = defaults.object(forKey: key) as? Int else { continue }
                                        let safe = min(max(0, saved), oldLength - 1)
                                        let length = min(144, oldLength - safe)
                                        let excerpt = oldNS.substring(with:
                                            NSRange(location: safe, length: length))
                                        let match = (epub.text as NSString).range(of: excerpt)
                                        let migrated = match.location != NSNotFound ? match.location
                                            : Int(Double(safe) / Double(oldLength) * Double(newLength))
                                        defaults.set(min(max(0, migrated), newLength - 1), forKey: key)
                                    }
                                }
                            }
                            // 只有新缓存完整且签名匹配才删除旧快照；跨书切换的后台写入不会重叠。
                            ReaderEPUBCacheWriter.queue.async {
                                let fm = FileManager.default
                                guard (try? ReaderEPUBSourceStamp.read(from: url)) == sourceStamp else { return }
                                let completed = (try? Data(contentsOf: stampURL)).flatMap {
                                    try? JSONDecoder().decode(ReaderEPUBSourceStamp.self, from: $0)
                                }
                                if completed != sourceStamp {
                                    do {
                                        let encoded = try JSONEncoder().encode(epub)
                                        try encoded.write(to: structuredCache, options: .atomic)
                                        guard (try? ReaderEPUBSourceStamp.read(from: url)) == sourceStamp else { return }
                                        try JSONEncoder().encode(sourceStamp).write(to: stampURL, options: .atomic)
                                    } catch {
                                        try? fm.removeItem(at: stampURL)
                                        return
                                    }
                                }
                                for obsolete in [oldV8, oldV7, oldV6, oldV5, oldV4, oldV3, oldV2, cache] {
                                    try? fm.removeItem(at: obsolete)
                                }
                            }
                        }
                        input = epub.text
                        structured = epub.headings
                        publisherStyles = epub.styles
                        publisherBreaks = epub.pageBreaks
                        locatorDocument = epub
                        locatorDigest = try? ReaderEPUBLocatorMapper.digest(for: url)
                    } else { throw ReaderError.unsupportedFormat }
                    // TXT 里常见日式引号：只转换阅读显示，不修改导入的文件
                    let displayText = type == "txt"
                        ? input.replacingOccurrences(of: "「", with: "“")
                               .replacingOccurrences(of: "」", with: "”")
                        : input
                    let normalized = type == "epub" ? displayText
                        : ReaderPaginator.normalize(displayText)
                    guard !normalized.isEmpty else { throw ReaderError.noText }
                    // 解析完正文立刻开始分页。语音索引不应阻塞读者看到第一屏；
                    // 原 SpeechManager 及 Azure/PCM 播放链路保持不变。
                    let parsedHeadings = structured
                    let parsedStyles = publisherStyles
                    let parsedBreaks = publisherBreaks
                    let stableDocument = locatorDocument
                    let stableDigest = locatorDigest
                    DispatchQueue.main.async {
                        guard self.loadToken == token else { return }
                        self.continuousSourceRevision = UUID()
                        self.sourceText = normalized
                        self.totalLength = (normalized as NSString).length
                        // 尊重 @AppStorage 的用户选择。超长 TXT 只通过计算属性临时滚动，
                        // 绝不污染下次 EPUB 启动时的滑动／淡入淡出偏好。
                        self.epubHeadings = parsedHeadings
                        self.epubStyles = parsedStyles
                        self.epubPageBreaks = parsedBreaks
                        self.epubDocumentForLocator = stableDocument
                        self.epubFileDigest = stableDigest
                        if let stableDocument, let stableDigest {
                            let map = ReaderEPUBLocatorMapper(document: stableDocument, digest: stableDigest)
                            let migrationKey = "ReaderEPUB.bookmarkMigration.v1.\(stableDigest)"
                            if !UserDefaults.standard.bool(forKey: migrationKey) {
                                ReaderEPUBBookmarkStore.mergeLegacy(self.bookmarks, using: map)
                                UserDefaults.standard.set(true, forKey: migrationKey)
                            }
                            let localBookmarks = ReaderEPUBBookmarkStore.list(digest: stableDigest)
                                .compactMap { map.resolve($0)?.offset }
                            if !localBookmarks.isEmpty {
                                self.bookmarks = Array(Set(self.bookmarks + localBookmarks)).sorted()
                                UserDefaults.standard.set(self.bookmarks, forKey: self.bookmarkKey)
                            }
                        }
                        // Migrate first, then initialize both renderers from one anchor.
                        let initialDefaults = UserDefaults.standard
                        if initialDefaults.object(forKey: self.offsetKey) == nil,
                           let legacy = initialDefaults.object(forKey: self.legacyKey) as? Int,
                           legacy > 0 {
                            initialDefaults.set(min(legacy * 500, (normalized as NSString).length - 1),
                                                forKey: self.offsetKey)
                        }
                        let localLocatorOffset: Int? = {
                            guard let stableDocument, let stableDigest,
                                  let stored = ReaderEPUBLocationStore.latest(digest: stableDigest) else { return nil }
                            return ReaderEPUBLocatorMapper(document: stableDocument, digest: stableDigest)
                                .resolve(stored)?.offset
                        }()
                        if let remembered = (initialDefaults.object(forKey: self.offsetKey) as? Int)
                            ?? localLocatorOffset {
                            let bounded = min(max(0, remembered), (normalized as NSString).length - 1)
                            if localLocatorOffset != nil { initialDefaults.set(bounded, forKey: self.offsetKey) }
                            self.tocAnchorOffset = bounded
                            self.scrollReadingOffset = bounded
                            #if DEBUG
                            print("[ReaderLocation] 恢复书籍位置，UTF16=\(bounded)")
                            #endif
                        }
                        self.indexedSpeechText = normalized as NSString
                        // A lightweight chapter index is built independently of
                        // slow CoreText pagination. Both use the original UTF-16
                        // coordinate space; this is scroll-only state.
                        DispatchQueue.global(qos: .userInitiated).async {
                            let chapterIndex = ReaderContinuousChapterIndex.make(
                                text: normalized, headings: parsedHeadings,
                                styles: parsedStyles)
                            DispatchQueue.main.async {
                                guard self.loadToken == token else { return }
                                self.continuousChapters = chapterIndex
                            }
                        }
                        self.store.markStarted(self.book)
                        if self.pageEffect == .scroll {
                            self.isLoading = false
                        }
                        // EPUB 必须和普通 TXT 一样真正执行 CoreText 后台分页。
                        // 滑动／淡入淡出只在第一页准备好以后结束封面加载状态。
                        self.requestPagination()

                        DispatchQueue.global(qos: .utility).async {
                            let indexed = ReaderSpeechIndexer.split(normalized)
                            DispatchQueue.main.async {
                                guard self.loadToken == token else { return }
                                self.speechTextPieces = indexed.pieces
                                self.speechPieceOffsets = indexed.positions
                            }
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.loadToken == token else { return }
                    self.isLoading = false
                    self.isPaginating = false
                    self.presentError(error.localizedDescription)
                    print("【Reader】打开失败：\(error)")
                }
            }
        }
    }

    // 点击顶部书名：播放/暂停共用同一入口，不重新建立播放器。
    private func toggleSpeech() {
        voicePreview.stop()
        if speech.isActive {
            speech.toggle(chunks: [], rate: systemSpeechRate(speechRate), voiceID: voiceID)
            return
        }
        if AzureSpeechKeychain.load() == nil {
            openAzureSettings()
            return
        }
        if book.fileType == "pdf" {
            if pdfSpeechChunks.isEmpty { preparePDFSpeech() }
            else { speech.toggle(chunks: pdfSpeechChunks,
                    rate: systemSpeechRate(speechRate), voiceID: voiceID,
                    pdfPages: pdfSpeechPageIndices) }
        } else if (pageEffect == .scroll && !sourceText.isEmpty) ||
                    pages.indices.contains(pageIndex) {
            // 仅在读者比后台索引更早按下播放时，兜底一次同步建索引。
            if speechTextPieces.isEmpty && !sourceText.isEmpty {
                let indexed = ReaderSpeechIndexer.split(sourceText)
                speechTextPieces = indexed.pieces
                speechPieceOffsets = indexed.positions
            }
            let visibleStart = pageEffect == .scroll ? visibleScrollOffset : pages[pageIndex].offset
            let visibleEnd = pageEffect == .scroll ? max(totalLength, (sourceText as NSString).length)
                : (pageIndex + 1 < pages.count ? pages[pageIndex + 1].offset : totalLength)
            let saved = UserDefaults.standard.object(forKey: speechOffsetKey) as? Int
            let resume = saved.flatMap { position -> Int? in
                (position >= visibleStart && position < visibleEnd) ? position : nil
            } ?? visibleStart
            startTextSpeech(at: resume)
        }
    }

    // TXT/EPUB：根据系统实际播报的全文 UTF-16 位置，高亮整段并同步翻页。
    // PDF：按页跟随朗读；固定版式中的段落精确着色暂不在此阶段处理。
    // 文字着色不修改 CoreText 的字体、行距和分页结果。
    private func followSpokenText(at absolutePosition: Int?) {
        // EPUB、TXT 都使用实际 Azure UTF-16 播放位置计算自然段范围。
        // 暂停保留最后一段；真正停止后清空，不会留下旧段落着色。
        if speech.isPaused && speech.isActive { return }
        guard speech.isActive,
              let absolutePosition, !sourceText.isEmpty, (pageEffect == .scroll || !pages.isEmpty) else {
            if spokenParagraph != nil { spokenParagraph = nil }
            return
        }
        let bookText = indexedSpeechText
        let bounded = min(max(0, absolutePosition), max(0, bookText.length - 1))
        let range = ReaderParagraphRange.at(bounded, in: bookText)
        if spokenParagraph != range { spokenParagraph = range }

        // In continuous reading the visual position and audio position are distinct.
        // Highlights are updated above, but speech does not steal the scroll viewport.
        if pageEffect == .scroll { return }
        let target = pageIndex(at: bounded, in: pages)
        guard target != pageIndex else { return }
        speechDrivenPageIndex = target
        if pageEffect == .scroll {
            scrollReadingOffset = bounded
            scrollJump = ReaderScrollJump(pageIndex: target, utf16Offset: bounded)
        }
        pageIndex = target
    }

    // TXT/EPUB: stable book-wide segments; an absolute offset selects the
    // cached MP3 segment and approximate playhead instead of generating a new
    // text suffix (which caused long delays on every reopen and jump).
    private func startTextSpeech(at utf16Offset: Int) {
        startTextSpeech(at: utf16Offset, startPaused: false)
    }

    private func startTextSpeech(at utf16Offset: Int, startPaused: Bool) {
        voicePreview.stop()
        guard !sourceText.isEmpty, !speechTextPieces.isEmpty else { return }
        let offset = min(max(0, utf16Offset), max(0, indexedSpeechText.length - 1))
        UserDefaults.standard.set(offset, forKey: speechOffsetKey)
        lastSpeechPositionSaved = offset
        let speed = systemSpeechRate(speechRate)
        if speech.seek(toUTF16Position: offset, rate: speed,
                       voiceID: voiceID, startPaused: startPaused) { return }
        speech.restart(chunks: speechTextPieces, rate: speed,
                       voiceID: voiceID, sourceOffsets: speechPieceOffsets,
                       startAtUTF16Position: offset, startPaused: startPaused)
    }

    private func preparePDFSpeech(startPaused: Bool = false) {
        preparingPDFSpeech = true
        let token = loadToken
        let speechToken = UUID()
        pdfSpeechToken = speechToken
        let url = fileURL
        let start = pdfPageIndex
        DispatchQueue.global(qos: .userInitiated).async {
            guard let doc = PDFDocument(url: url) else {
                DispatchQueue.main.async {
                    guard self.loadToken == token, self.pdfSpeechToken == speechToken else { return }
                    self.preparingPDFSpeech = false
                    self.presentError("无法提取 PDF 文字")
                }
                return
            }
            var result: [String] = []
            var sourcePages: [Int?] = []
            for index in start..<doc.pageCount {
                if let str = doc.page(at: index)?.string {
                    let parts = TextChunker.make(str)
                    result.append(contentsOf: parts)
                    sourcePages.append(contentsOf: Array(repeating: Optional(index), count: parts.count))
                }
            }
            DispatchQueue.main.async {
                guard self.loadToken == token, self.pdfSpeechToken == speechToken else { return }
                self.preparingPDFSpeech = false
                guard !result.isEmpty else {
                    self.presentError("此 PDF 没有可提取的文字，可能是扫描版")
                    return
                }
                self.pdfSpeechChunks = result
                self.pdfSpeechPageIndices = sourcePages
                self.speech.toggle(chunks: result,
                    rate: self.systemSpeechRate(self.speechRate), voiceID: self.voiceID,
                    pdfPages: sourcePages, startPaused: startPaused)
            }
        }
    }

    // MARK: - 锁屏与灵动岛实时活动同步

    /// The bar follows the currently spoken chapter, never the percentage of the book.
    /// EPUB/TXT: Azure's confirmed audible UTF-16 word position.
    /// PDF: currently spoken page within the outline chapter (page-granular approximation).
    private func spokenChapterSnapshot() -> (title: String, progress: Double) {
        if let document = pdfDocument, document.pageCount > 0 {
            return ReaderNavigationResolver.chapterSnapshot(
                markers: pdfChapterStopsCache.map { ($0.page, $0.title) },
                position: min(max(speech.readingPDFPage ?? pdfPageIndex, 0), document.pageCount - 1),
                length: document.pageCount, fallbackTitle: book.title)
        }
        let fallback = pages.indices.contains(pageIndex) ? pages[pageIndex].offset : 0
        let markers: [(offset: Int, title: String)] = chapters.map { chapter in
            let offset = chapter.offset >= 0 ? chapter.offset :
                (pages.indices.contains(chapter.location) ? pages[chapter.location].offset : -1)
            return (offset, chapter.title)
        }
        return ReaderNavigationResolver.chapterSnapshot(markers: markers,
            position: speech.readingUTF16Position ?? fallback, length: totalLength, fallbackTitle: book.title)
    }

    private func syncReaderMedia(forceStart: Bool = false, forceUpdate: Bool = false) {
        guard speech.isActive, store.playbackBookID == book.id,
              mediaCoordinator.needsRefresh(playing: !speech.isPaused, buffering: speech.isBuffering,
                                            force: forceStart || forceUpdate) else { return }
        let snapshot = spokenChapterSnapshot()
        let total = pdfDocument.map { max(1, $0.pageCount) } ?? max(1, pages.count)
        let page = pdfDocument != nil ? (speech.readingPDFPage ?? pdfPageIndex) : pageIndex
        let latest = store.books.first(where: { $0.id == book.id }) ?? book
        mediaCoordinator.synchronize(.init(bookID: book.id.uuidString, title: latest.title,
            author: latest.author, chapter: snapshot.title, progress: snapshot.progress,
            currentPage: min(max(page + 1, 1), total), totalPages: total,
            playing: !speech.isPaused, buffering: speech.isBuffering,
            coverSource: ReaderMediaCoordinator.coverSource(for: latest), isDark: effectiveDark),
            forceStart: forceStart, forceUpdate: forceUpdate,
            coverProvider: { store.coverImage(for: latest) })
    }

    private func endReaderMedia() {
        mediaCoordinator.end(bookID: book.id.uuidString)
    }

    private func handleLiveActivityCommand(_ command: ReaderLiveActivityCommand) {
        switch command {
        case .togglePlayback:
            // The system may still be showing the previous icon while processing a tap.
            // Always resolve the action from the authoritative player state.
            setSpeechPlayback(shouldPlay: !speech.isActive || speech.isPaused)
        case .playbackPlay:
            setSpeechPlayback(shouldPlay: true)
        case .playbackPause:
            setSpeechPlayback(shouldPlay: false)
        case .previousChapter:
            navigateChapter(by: -1)
        case .nextChapter:
            navigateChapter(by: 1)
        }
    }

    /// Idempotent transport commands apply to the speech engine first.
    /// Always publish the resulting system media state before the heavier
    /// chapter/cover/ActivityKit synchronization; `defer` also covers duplicate
    /// commands delivered after a rapid lock-screen tap.
    private func setSpeechPlayback(shouldPlay: Bool) {
        defer {
            ReaderNowPlayingManager.shared.publishPlaybackState(
                bookID: book.id.uuidString,
                isPlaying: speech.isActive && !speech.isPaused
            )
            // State is already published. Chapter/artwork work must not hold up
            // the remote command's acknowledgement or republish identical artwork.
            DispatchQueue.main.async { self.syncReaderMedia() }
        }
        if shouldPlay {
            guard !speech.isActive || speech.isPaused else { return }
            toggleSpeech()
        } else {
            guard speech.isActive && !speech.isPaused else { return }
            toggleSpeech()
        }
    }

    private func markLiveActivityCommandRouterReadyIfPossible() {
        guard !isLoading, !isPaginating else { return }
        ReaderLiveActivityCommandRouter.shared.markReady(bookID: book.id.uuidString)
    }

    /// Uses EPUB/TXT heading offsets where available. PDFs use the document outline;
    /// if a PDF has no outline, the buttons fall back to previous/next page.
    private func navigateChapter(by direction: Int) {
        guard direction != 0 else { return }

        if let document = pdfDocument {
            let stops = pdfChapterStopsCache
            guard !stops.isEmpty else {
                let targetPage = pdfPageIndex + direction
                guard targetPage >= 0, targetPage < document.pageCount else { return }
                goTo(targetPage)
                return
            }
            guard let targetIndex = ReaderNavigationResolver.adjacentChapterIndex(
                starts: stops.map(\.page), position: pdfPageIndex, direction: direction) else { return }
            goTo(stops[targetIndex].page)
            return
        }

        if pageEffect == .scroll {
            let available = displayedChapters.filter { $0.title != "开始阅读" && $0.offset >= 0 }
            guard !available.isEmpty else { turnPageFromEdge(direction); return }
            guard let target = ReaderNavigationResolver.adjacentChapterIndex(
                starts: available.map(\.offset), position: visibleScrollOffset, direction: direction) else { return }
            goToChapter(available[target])
            return
        }
        guard !pages.isEmpty else { return }
        let realChapters = chapters.filter { $0.title != "开始阅读" }
        guard !realChapters.isEmpty else {
            // TXT books without recognizable chapter headings still get useful controls.
            let targetPage = pageIndex + direction
            guard pages.indices.contains(targetPage) else { return }
            goTo(targetPage)
            return
        }

        let position = speech.readingUTF16Position
            ?? tocAnchorOffset
            ?? (pages.indices.contains(pageIndex) ? pages[pageIndex].offset : 0)
        func startOffset(_ chapter: ReaderChapter) -> Int {
            if chapter.offset >= 0 { return chapter.offset }
            if pages.indices.contains(chapter.location) { return pages[chapter.location].offset }
            return 0
        }
        guard let targetIndex = ReaderNavigationResolver.adjacentChapterIndex(
            starts: realChapters.map(startOffset), position: position, direction: direction) else { return }
        goToChapter(realChapters[targetIndex])
    }

    private func pdfChapterStops(in document: PDFDocument) -> [ReaderPDFChapterStop] {
        guard let root = document.outlineRoot else { return [] }
        var found: [ReaderPDFChapterStop] = []

        func visit(_ outline: PDFOutline) {
            for childIndex in 0..<outline.numberOfChildren {
                guard let child = outline.child(at: childIndex) else { continue }
                if let page = child.destination?.page,
                   let label = child.label?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !label.isEmpty {
                    let index = document.index(for: page)
                    if index >= 0 && index < document.pageCount {
                        found.append(ReaderPDFChapterStop(page: index, title: label))
                    }
                }
                visit(child)
            }
        }

        visit(root)
        let sorted = found.sorted { $0.page < $1.page }
        var seenPages = Set<Int>()
        return sorted.filter { seenPages.insert($0.page).inserted }
    }

    private func reportSpeechError(_ message: String) {
        // Retry callbacks and navigation can deliver the same speech failure
        // repeatedly. Keep one actionable alert; allow future errors after a
        // cooldown rather than hiding a persistent Azure configuration issue.
        let now = ProcessInfo.processInfo.systemUptime
        if lastReportedSpeechError == message,
           now - lastReportedSpeechErrorTime < 45 { return }
        lastReportedSpeechError = message
        lastReportedSpeechErrorTime = now
        presentError(message)
    }

    private func presentError(_ message: String) {
        errorMessage = message
        showingError = true
    }
}
