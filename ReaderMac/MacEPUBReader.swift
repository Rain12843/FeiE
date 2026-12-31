
import SwiftUI
import Foundation
import AVFoundation
import AppKit

// MARK: - 阅读模式

enum MacEPUBReadingMode: String, CaseIterable, Identifiable {
    case scroll = "滚动"
    case fade = "淡入淡出"

    var id: String { rawValue }

    var isPaged: Bool {
        self != .scroll
    }
}

// 每次翻页生成新 ID，确保连续点击都能被处理。
struct MacEPUBPageCommand: Equatable {
    let id = UUID()
    let direction: Int

    init(_ direction: Int) {
        self.direction = direction < 0 ? -1 : 1
    }
}

// MARK: - 字体和阅读主题（仅 Mac）

enum MacEPUBTypeface: String, CaseIterable, Identifiable {
    case system = "系统"
    case songti = "宋体"
    case heiti = "黑体"
    var id: String { rawValue }
}

enum MacEPUBReaderTheme: String, CaseIterable, Identifiable {
    case system = "跟随系统"
    case light = "浅色"
    case dark = "深色"
    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

// MARK: - EPUB 阅读页面

@MainActor
struct MacEPUBReader: View {

    let book: MacBook
    let url: URL

    init(book: MacBook, url: URL, speech: MacAzureSpeechPlayer? = nil) {
        self.book = book
        self.url = url
        _speech = StateObject(wrappedValue: speech ?? MacAzureSpeechPlayer())
    }

    // MARK: 文档数据

    @State private var epubResources: MacEPUBResources?
    @State private var document: EPUBParser.Document?
    @State private var chapters: [MacEPUBChapter] = []
    @State private var chapterRevision = UUID()
    @State private var documentLength = 0
    @State private var epubFileDigest: String?

    // MARK: 阅读位置

    @State private var jump: MacTextJump?
    @State private var pageCommand: MacEPUBPageCommand?
    @State private var epubSpineCommand: MacEPUBPageCommand?
    @State private var hoveredPageEdge: Int?
    @State private var bookmarkRevision = 0

    @State private var currentOffset = 0
    @State private var followsSpeechPosition = true
    @State private var speechSessionID = UUID()
    @State private var activeChapterID: Int?
    // 同一个 App 中的多窗口使用独立会话 ID，菜单命令只发给当前阅读器。
    @State private var readerSessionID = UUID()
    // 不订阅播放中心的 UI 更新，避免 TextKit 和菜单栏互相触发刷新。
    private var playbackHub: ReaderMacPlaybackHub { ReaderMacPlaybackHub.shared }
    @State private var lastHistoryWrite = Date.distantPast
    @State private var lastHistoryOffset = -1

    // MARK: 界面状态

    @State private var fontSize: CGFloat = 18
    @State private var showChapterSidebar = false
    @State private var isLoading = true
    @State private var loadingCover: NSImage?
    @State private var errorMessage: String?

    // MARK: 搜索

    @State private var searchText = ""
    @State private var searchOffset = 0
    @State private var lastSearchMatch: NSRange?
    @State private var showSearchNotFound = false
    @FocusState private var searchFocused: Bool

    // MARK: 阅读模式、字体与主题

    @AppStorage("ReaderMac.epub.readingMode")
    private var readingModeRaw = MacEPUBReadingMode.scroll.rawValue

    @AppStorage("ReaderMac.epub.typeface")
    private var typefaceRaw = MacEPUBTypeface.system.rawValue

    @AppStorage("ReaderMac.epub.theme")
    private var themeRaw = MacEPUBReaderTheme.system.rawValue

    @State private var showTypographyPopover = false
    @State private var showSearchResults = false
    @State private var titlebarWindowWidth: CGFloat = 1200
    @State private var readingAreaWidth: CGFloat = 900

    // Keep the titlebar accessory independent of TextKit/WebKit scroll updates.
    private var accessoryWidth: CGFloat {
        if titlebarWindowWidth < 850 { return 210 }
        if titlebarWindowWidth < 1160 { return 345 }
        return 465
    }

    // 只在工具栏本身需要变化时刷新 NSHostingView。
    // 正文点击、DOM 定位、滚动和朗读进度可能每秒更新多次，
    // 这些更新不应该重新测量 macOS 标题栏附件的布局。
    private var accessoryContentRevision: String {
        [
            book.id.uuidString,
            String(Int(fontSize)),
            readingModeRaw,
            String(describing: speech.phase),
            String(speech.isActive),
            speechVoiceID,
            String(speechRate),
            String(showTypographyPopover),
            String(showSpeechSettings),
            String(showSearchResults),
            searchText,
            String(searchFocused),
            String(bookmarkRevision),
            String(isCurrentBookmarked),
            String(Int(accessoryWidth))
        ].joined(separator: "\u{001F}")
    }

    // MARK: Azure 朗读（仅 Mac；没有 Apple 本地语音回退）
    @StateObject private var speech: MacAzureSpeechPlayer
    @State private var showSpeechSettings = false
    @State private var speechKeyDraft = ""
    @State private var speechSettingsMessage: String?
    @State private var speechTestTask: Task<Void, Never>?
    @State private var speechTestAudio: AVAudioPlayer?
    @AppStorage("ReaderMac.azure.voiceID")
    private var speechVoiceID = MacAzureVoices.defaultID
    @AppStorage("ReaderMac.azure.region")
    private var speechRegion = "northcentralus"
    @AppStorage("ReaderMac.azure.rate")
    private var speechRate = 1.0

    private var readingMode: MacEPUBReadingMode {
        MacEPUBReadingMode(rawValue: readingModeRaw) ?? .scroll
    }

    private var typeface: MacEPUBTypeface {
        MacEPUBTypeface(rawValue: typefaceRaw) ?? .system
    }

    private var readerTheme: MacEPUBReaderTheme {
        MacEPUBReaderTheme(rawValue: themeRaw) ?? .system
    }

    @Environment(\.colorScheme) private var systemColorScheme

    private var isDarkReaderTheme: Bool {
        switch readerTheme {
        case .dark: return true
        case .light: return false
        case .system: return systemColorScheme == .dark
        }
    }

    // MARK: 持久化 Key

    private var historyKey: String {
        "ReaderMac.\(book.fileType).offset.\(book.id.uuidString)"
    }

    private var fontKey: String {
        "ReaderMac.\(book.fileType).font.\(book.id.uuidString)"
    }

    // MARK: 阅读进度

    private var progress: Double {
        guard documentLength > 0 else {
            return 0
        }

        let value = Double(currentOffset)
            / Double(documentLength)

        return min(1, max(0, value))
    }

    private var progressText: String {
        String(format: "%.2f%%", progress * 100)
    }

    private var activeChapterTitle: String {
        guard let id = activeChapterID else {
            return "正在阅读"
        }

        return chapters.first {
            $0.id == id
        }?.title ?? "正在阅读"
    }

    private var compactChapterTitle: String {
        let title = activeChapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        // Prefer the book's own numbering (including volume/part numbering).
        let pattern = #"^(?:第\s*[0-9０-９零〇一二三四五六七八九十百千万两]+\s*[章回节卷部篇集]|(?i:chapter|part|book)\s+[0-9IVXLCDM]+|[0-9０-９]+)"#
        if let range = title.range(of: pattern, options: .regularExpression) {
            return String(title[range])
        }
        if let index = chapters.firstIndex(where: { $0.id == activeChapterID }) {
            return "第\(index + 1)章"
        }
        return "目录"
    }

    private var displayedChapterTitle: String {
        // The progress indicator occupies the center of the reading area.
        // Reserve room for the book name, icons, spacing and half its width.
        let bookWidth: CGFloat = titlebarWindowWidth < 850 ? 90 : 140
        let available = max(0, readingAreaWidth / 2 - bookWidth - 140)
        let titleWidth = (activeChapterTitle as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .medium)
        ]).width
        return titlebarWindowWidth >= 850 && titleWidth <= available
            ? activeChapterTitle : compactChapterTitle
    }

    // MARK: 主界面

    private var readerContent: some View {
        Group {
            if let document {
                readingLayout(document)
            } else if isLoading {
                MacBookLoadingView(title: book.title, cover: loadingCover)
            } else {
                ContentUnavailableView(
                    book.fileType == "txt" ? "TXT 打开失败" : "EPUB 打开失败",
                    systemImage: "exclamationmark.triangle",
                    description: Text(
                        errorMessage ?? "未知错误"
                    )
                )
            }
        }

        .background(MacWindowFocusObserver(onWindow: { window in
            playbackHub.bindWindow(sessionID: readerSessionID, window: window)
        }) { active in
            guard active else { return }
            playbackHub.attach(sessionID: readerSessionID, title: book.title)
            syncPlaybackStatus()
        })
        .preferredColorScheme(readerTheme.colorScheme)
        .onAppear {
            // 旧版保存的“翻页”模式现已删除，迁移到滚动。
            if MacEPUBReadingMode(rawValue: readingModeRaw) == nil {
                readingModeRaw = MacEPUBReadingMode.scroll.rawValue
            }
            speechRate = min(1.5, max(1.0, speechRate))
            syncPlaybackStatus()
        }
        .task(id: book.id) {
            await loadBook()
        }
        .onDisappear {
            epubResources = nil
            // 先保存朗读推进的位置，再终止网络与音频。
            if document != nil {
                UserDefaults.standard.set(currentOffset, forKey: historyKey)
                saveEPUBLocator(currentOffset)
            }
            speech.stop()
            speechTestTask?.cancel()
            speechTestAudio?.stop()
            playbackHub.detach(sessionID: readerSessionID)
        }
    }

    private var playbackContent: some View {
        readerContent
        .onReceive(NotificationCenter.default.publisher(for: .readerMacToggleSpeech)) { notification in
            guard notification.userInfo?["sessionID"] as? UUID == readerSessionID,
                  let document else { return }
            switch speech.phase {
            case .idle: startSpeech(at: currentOffset, document: document)
            case .loading: speech.stop()
            case .playing: speech.pause()
            case .paused: speech.resume()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerMacPlaySpeech)) { notification in
            guard notification.userInfo?["sessionID"] as? UUID == readerSessionID else { return }
            speech.resume()
            syncPlaybackStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerMacPauseSpeech)) { notification in
            guard notification.userInfo?["sessionID"] as? UUID == readerSessionID else { return }
            speech.pause()
            syncPlaybackStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerMacStopSpeech)) { notification in
            guard notification.userInfo?["sessionID"] as? UUID == readerSessionID else { return }
            speech.stop()
            syncPlaybackStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerMacSpeechSettings)) { notification in
            guard notification.userInfo?["sessionID"] as? UUID == readerSessionID else { return }
            showSpeechSettings = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerMacReaderCommand)) { notification in
            guard notification.userInfo?["sessionID"] as? UUID == readerSessionID,
                  let raw = notification.userInfo?["command"] as? String,
                  let command = ReaderMacReaderCommand(rawValue: raw) else { return }
            handleReaderCommand(command)
        }
    }

    var body: some View {
        playbackContent
        .sheet(isPresented: $showSearchResults) {
            if let document {
                MacBookSearchSheet(text: document.text, chapters: chapters, query: $searchText) { hit in
                    searchOffset = NSMaxRange(hit.range)
                    lastSearchMatch = hit.range
                    navigate(to: hit.range.location)
                }
                .id(book.id)
            }
        }
        .onChange(of: searchText) { _, _ in
            searchOffset = currentOffset
            lastSearchMatch = nil
        }
        .onChange(of: speech.phase) { _, _ in syncPlaybackStatus() }
        .onChange(of: activeChapterID) { _, _ in syncPlaybackStatus() }
        .onChange(of: speechVoiceID) { _, _ in syncPlaybackStatus() }
        .onChange(of: speechRate) { _, _ in syncPlaybackStatus() }
        .onChange(of: speech.activeRange) { _, spoken in
            if followsSpeechPosition, let spoken {
                // 只使用原全文 UTF-16 坐标；不创建新的目录跳转事件。
                saveReadingPosition(spoken.location)
            }
        }
        .onChange(of: speechVoiceID) { _, newVoice in
            if speech.isActive {
                speech.restart(voice: newVoice, rate: speechRate)
            }
        }
        // 拖动滑轨时仅改变预览数字；松开滑轨后再重建音频，避免反复请求。
        .alert("Azure 朗读失败", isPresented: Binding(
            get: { speech.errorMessage != nil },
            set: { if !$0 { speech.clearError() } }
        )) {
            Button("确定", role: .cancel) { speech.clearError() }
        } message: {
            Text(speech.errorMessage ?? "未知错误")
        }
        .alert(
            "未找到搜索内容",
            isPresented: $showSearchNotFound
        ) {
            Button("确定", role: .cancel) {}
        } message: {
            Text("没有找到“\(searchText)”")
        }
    }

    private var currentSpokenRange: NSRange? {
        guard speech.phase != .idle else { return nil }
        return speech.highlightedParagraph
    }

    // MARK: - 阅读布局

    private func readingLayout(
        _ document: EPUBParser.Document
    ) -> some View {
        // EPUB/TXT 共用正文排版、朗读控制、目录、搜索和窗口适配。
        // 展开的目录保持浮层，不改变 TextKit 的文本容器宽度。
        Group {
            if book.fileType == "epub" {
                PublisherEPUBReaderView(
                    url: url, title: book.title, document: document,
                    initialOffset: currentOffset,
                    // 仅在真正播放／暂停时展示对应段落。合成下一段的等待期或停止后
                    // 立即清空 WebKit 高亮，不让上一段的黄色残留在页面上。
                    spokenOffset: (speech.phase == .playing || speech.phase == .paused)
                        ? speech.activeRange?.location : nil,
                    onPositionChange: { offset in saveReadingPosition(offset) },
                    onReturnToReader: { offset in navigate(to: offset) },
                    onSpeakAt: { offset in startSpeech(at: offset, document: document) },
                    embedded: true,
                    loadingCover: loadingCover,
                    navigationOffset: jump?.offset,
                    navigationID: jump?.id,
                    fontScale: fontSize / 18,
                    spokenRangeLength: speech.activeRange?.length,
                    spineCommand: epubSpineCommand,
                    onLinkNavigation: { followsSpeechPosition = false; speech.stop(); syncPlaybackStatus() },
                    onManualScroll: { followsSpeechPosition = false },
                    speechSessionID: speechSessionID,
                    onChapterNavigation: { followsSpeechPosition = false }
                )
            } else {
                MacEPUBTextView(
            document: document,
            bookID: book.id,
            fontSize: fontSize,
            typeface: typeface,
            darkMode: isDarkReaderTheme,
            jump: jump,
            readingMode: readingMode,
            pageCommand: pageCommand,
            speechRange: currentSpokenRange,
            onSpeechStart: { offset in
                startSpeech(at: offset, document: document)
            },
            onReadingPosition: { offset in
                saveReadingPosition(offset)
            },
            onManualScroll: { followsSpeechPosition = false }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .leading) {
            chapterOverlay()
        }
        // 上一页／下一页改在正文两侧悬浮。鼠标靠近边缘时出现，离开自动隐藏。
        .overlay(alignment: .leading) {
            if book.fileType == "epub" || readingMode.isPaged {
                edgePageButton(-1)
            }
        }
        .overlay(alignment: .trailing) {
            if book.fileType == "epub" || readingMode.isPaged {
                edgePageButton(1).padding(.trailing, 18) // 避让 WebKit/TextKit 滚动条
            }
        }
        .clipped()
        .onGeometryChange(for: CGFloat.self) { geometry in
            // Quantize width so live resizing does not redraw the reader per pixel.
            floor(geometry.size.width / 32) * 32
        } action: { width in
            readingAreaWidth = width
        }
        // 右侧控件由 AppKit 标题栏附件持有，而非 SwiftUI toolbar primaryAction。
        // 阅读滚动和 SwiftUI toolbar 重排不会再改变右侧控件的位置。
        .background {
            ReaderMacRightTitlebarAccessory(
                content: AnyView(rightTitlebarControls(document)),
                revision: accessoryContentRevision,
                width: accessoryWidth,
                onWindowWidthChange: { newWidth in
                    // Rebuild SwiftUI only when the toolbar crosses a layout breakpoint,
                    // not for every pixel of an NSWindow live-resize gesture.
                    func group(_ width: CGFloat) -> Int {
                        if width < 850 { return 0 }
                        if width < 1160 { return 1 }
                        return 2
                    }
                    if group(newWidth) != group(titlebarWindowWidth) {
                        titlebarWindowWidth = newWidth
                    }
                }
            )
            .frame(width: 0, height: 0)
        }
        .toolbar {
            // 左侧仍使用系统工具栏，保留原生侧边栏按钮。
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 8) {
                    Text(book.title)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .frame(maxWidth: titlebarWindowWidth < 850 ? 90 : 140, alignment: .leading)
                    titlebarChapterButton()
                }
            }
            // macOS 在标题栏中央放置 principal 项；阅读进度不再随右侧附件移动。
            ToolbarItem(placement: .principal) {
                Group {
                    if titlebarWindowWidth >= 850 {
                        titlebarProgress()
                            .frame(width: 160, height: 32, alignment: .center)
                    } else {
                        Text(progressText)
                            .font(.system(size: 12, weight: .medium))
                            .monospacedDigit()
                            .frame(width: 56, height: 32)
                    }
                }
            }
        }
    }

    // 原生右侧标题栏附件：窗口缩小时依次收起搜索框和低频菜单。
    // 所有模式都为最右侧保留 18pt，避免工具按钮贴近窗口边缘。
    @ViewBuilder
    private func rightTitlebarControls(_ document: EPUBParser.Document) -> some View {
        HStack(spacing: accessoryWidth < 340 ? 3 : 6) {
            // 多余空间集中在整组左侧，不让书签与搜索之间出现弹性空白。
            Spacer(minLength: 0)
            titlebarSpeechControls(document)
            if accessoryWidth >= 400 {
                titlebarTypographyButton()
                if book.fileType == "txt" { titlebarModePicker() }
                titlebarBookmarkButton()
                titlebarSearch(document)
            } else if accessoryWidth >= 280 {
                titlebarTypographyButton()
                if book.fileType == "txt" { titlebarModePicker() }
                titlebarBookmarkButton()
                compactSearchButton(document)
            } else {
                Menu {
                    Button("主题与字体…") { showTypographyPopover = true }
                    if book.fileType == "txt" {
                        Button("滚动阅读") { readingModeRaw = MacEPUBReadingMode.scroll.rawValue }
                        Button("淡入淡出") { readingModeRaw = MacEPUBReadingMode.fade.rawValue }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 16))
                        .frame(width: 27, height: 32)
                }
                .menuStyle(.borderlessButton)
                .popover(isPresented: $showTypographyPopover, arrowEdge: .bottom) {
                    typographyPanel()
                }
                titlebarBookmarkButton()
                compactSearchButton(document)
            }
        }
        .padding(.trailing, 18)
        .frame(width: accessoryWidth, height: 34, alignment: .trailing)
    }

    // EPUB 的按钮切换原书 spine，TXT 淡入淡出时交给现有 TextKit 翻页。
    private func turnPage(_ direction: Int) {
        if book.fileType == "epub" {
            epubSpineCommand = MacEPUBPageCommand(direction)
        } else if readingMode.isPaged {
            pageCommand = MacEPUBPageCommand(direction)
        }
    }

    private func edgePageButton(_ direction: Int) -> some View {
        ZStack {
            Color.clear.contentShape(Rectangle())
            Button { turnPage(direction) } label: {
                Image(systemName: direction < 0 ? "chevron.left" : "chevron.right")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 66)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .shadow(radius: 3, y: 1)
            }
            .buttonStyle(.plain)
            .opacity(hoveredPageEdge == direction ? 1 : 0)
            .allowsHitTesting(hoveredPageEdge == direction)
            .accessibilityLabel(direction < 0 ? "上一页" : "下一页")
            .help(direction < 0 ? "上一页／上一章节" : "下一页／下一章节")
        }
        .frame(width: 50)
        .frame(maxHeight: .infinity)
        .onHover { inside in
            if inside { hoveredPageEdge = direction }
            else if hoveredPageEdge == direction { hoveredPageEdge = nil }
        }
        .animation(.easeInOut(duration: 0.18), value: hoveredPageEdge)
    }

    private var epubBookmarks: [ReaderEPUBLocator] {
        guard let digest = epubFileDigest else { return [] }
        return ReaderEPUBBookmarkStore.list(digest: digest)
    }

    private var txtBookmarks: [Int] {
        UserDefaults.standard.array(forKey: "ReaderMac.txt.bookmarks.v1.\(book.id.uuidString)") as? [Int] ?? []
    }

    private func currentBookmarkLocator() -> ReaderEPUBLocator? {
        guard book.fileType == "epub", let document, let digest = epubFileDigest else { return nil }
        // 若 WebKit 已记录当前 DOM 文本节点，优先保留精确节点路径。
        if let exact = ReaderEPUBLocationStore.latest(digest: digest),
           exact.domPath != nil, abs(exact.flatUTF16 - currentOffset) <= 48 { return exact }
        return ReaderEPUBLocatorMapper(document: document, digest: digest).locator(at: currentOffset)
    }

    private var isCurrentBookmarked: Bool {
        if book.fileType == "txt" { return txtBookmarks.contains(where: { abs($0 - currentOffset) < 24 }) }
        guard let locator = currentBookmarkLocator() else { return false }
        return epubBookmarks.contains { $0.spineHref == locator.spineHref && abs($0.localUTF16 - locator.localUTF16) < 24 }
    }

    private func toggleCurrentBookmark() {
        if book.fileType == "txt" {
            var saved = txtBookmarks
            if let i = saved.firstIndex(where: { abs($0 - currentOffset) < 24 }) { saved.remove(at: i) }
            else { saved.append(currentOffset) }
            UserDefaults.standard.set(Array(saved.sorted().prefix(80)), forKey: "ReaderMac.txt.bookmarks.v1.\(book.id.uuidString)")
        } else if let locator = currentBookmarkLocator() {
            ReaderEPUBBookmarkStore.toggle(locator)
        }
        bookmarkRevision += 1
    }

    private func removeBookmark(at index: Int) {
        if book.fileType == "txt" {
            var saved = txtBookmarks
            guard saved.indices.contains(index) else { return }
            saved.remove(at: index)
            UserDefaults.standard.set(saved, forKey: "ReaderMac.txt.bookmarks.v1.\(book.id.uuidString)")
        } else if let digest = epubFileDigest {
            var saved = epubBookmarks
            guard saved.indices.contains(index) else { return }
            saved.remove(at: index)
            ReaderEPUBBookmarkStore.replace(digest: digest, with: saved)
        }
        bookmarkRevision += 1
    }

    private func jumpToBookmark(_ locator: ReaderEPUBLocator) {
        guard let document, let digest = epubFileDigest else { return }
        if let result = ReaderEPUBLocatorMapper(document: document, digest: digest).resolve(locator) {
            // 保存精准 DOM 锚点，让 WebKit 能直接跳到原文节点。
            var exact = locator
            exact.flatUTF16 = result.offset
            ReaderEPUBLocationStore.save(exact)
            navigate(to: result.offset)
        }
    }

    private func titlebarBookmarkButton() -> some View {
        // revision 是对书签变更的显式 UI 依赖，避免只更改 UserDefaults 时菜单不刷新。
        let _ = bookmarkRevision
        let epubSaved = epubBookmarks
        let txtSaved = txtBookmarks
        return Menu {
            Button(isCurrentBookmarked ? "取消当前位置书签" : "添加当前位置书签",
                   systemImage: isCurrentBookmarked ? "bookmark.slash" : "bookmark.fill") {
                toggleCurrentBookmark()
            }
            Divider()
            if book.fileType == "epub" {
                if epubSaved.isEmpty { Text("暂无书签") }
                ForEach(epubSaved.indices, id: \.self) { index in
                    Menu {
                        Button("跳转到书签") { jumpToBookmark(epubSaved[index]) }
                        Button("删除书签", role: .destructive) { removeBookmark(at: index) }
                    } label: {
                        Label(epubSaved[index].quote.isEmpty
                              ? "位置 \(index + 1)" : String(epubSaved[index].quote.prefix(25)),
                              systemImage: "bookmark")
                    }
                }
            } else {
                if txtSaved.isEmpty { Text("暂无书签") }
                ForEach(txtSaved.indices, id: \.self) { index in
                    Menu {
                        Button("跳转到书签") { navigate(to: txtSaved[index]) }
                        Button("删除书签", role: .destructive) { removeBookmark(at: index) }
                    } label: {
                        Label("位置 \(index + 1) · " + String(format: "%.1f%%",
                              Double(txtSaved[index]) / Double(max(1, documentLength)) * 100),
                              systemImage: "bookmark")
                    }
                }
            }
        } label: {
            Image(systemName: isCurrentBookmarked ? "bookmark.fill" : "bookmark")
                .font(.system(size: 16))
                .foregroundStyle(isCurrentBookmarked ? Color.accentColor : Color.primary)
                .frame(width: 30, height: 32)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden) // 只显示书签图标，移除右侧系统自动绘制的下拉箭头。
        .frame(width: 30, height: 32)
        .help("书签：添加、跳转和删除")
        .accessibilityLabel("书签")
    }

    private func compactSearchButton(_ document: EPUBParser.Document) -> some View {
        Button { showSearchResults = true } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15))
                .frame(width: 29, height: 32)
        }
        .buttonStyle(.plain)
        .help("全文搜索")
    }

    // MARK: - 快捷键、菜单栏共享控制

    private func syncPlaybackStatus() {
        playbackHub.update(
            sessionID: readerSessionID,
            title: book.title,
            chapter: activeChapterTitle,
            progress: progress,
            phase: speech.phase,
            voice: MacAzureVoices.name(for: speechVoiceID),
            rate: speechRate,
            cover: loadingCover
        )
    }

    private func handleReaderCommand(_ command: ReaderMacReaderCommand) {
        switch command {
        case .chapters:
            guard document != nil else { return }
            showChapterSidebar.toggle()
        case .toggleBookmark:
            guard document != nil else { return }
            toggleCurrentBookmark()
        case .search:
            guard document != nil else { return }
            showSearchResults = true
        case .searchNext:
            guard let document else { return }
            searchNext(in: document)
        case .searchPrevious:
            guard let document else { return }
            searchPrevious(in: document)
        case .fontIncrease:
            setFontSize(fontSize + 1)
        case .fontDecrease:
            setFontSize(fontSize - 1)
        case .fontReset:
            setFontSize(18)
        case .typography:
            showTypographyPopover.toggle()
        case .modeScroll:
            if book.fileType == "txt" { readingModeRaw = MacEPUBReadingMode.scroll.rawValue }
        case .modeFade:
            if book.fileType == "txt" { readingModeRaw = MacEPUBReadingMode.fade.rawValue }
        case .previousChapter:
            stepChapter(-1)
        case .nextChapter:
            stepChapter(1)
        case .previousPage:
            guard book.fileType == "epub" || readingMode.isPaged else { return }
            turnPage(-1)
        case .nextPage:
            guard book.fileType == "epub" || readingMode.isPaged else { return }
            turnPage(1)
        }
    }

    private func stepChapter(_ direction: Int) {
        guard document != nil, !chapters.isEmpty else { return }
        if direction < 0 {
            // 从章节中间返回本章开头；已在章首则返回前一章。
            if let previous = chapters.last(where: { $0.offset < currentOffset }) {
                navigate(to: previous.offset, preservingSpeech: true)
            }
        } else if let next = chapters.first(where: { $0.offset > currentOffset }) {
            navigate(to: next.offset, preservingSpeech: true)
        }
    }

    private func searchPrevious(in document: EPUBParser.Document) {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { searchFocused = true; return }
        let content = document.text as NSString
        // 以当前选中位置之前为界，排除当前这个匹配项。
        let boundary = max(0, min(lastSearchMatch?.location ?? currentOffset, content.length))
        var match = content.range(
            of: keyword,
            options: [.backwards, .caseInsensitive],
            range: NSRange(location: 0, length: boundary)
        )
        if match.location == NSNotFound {
            match = content.range(of: keyword, options: [.backwards, .caseInsensitive])
        }
        guard match.location != NSNotFound else {
            showSearchNotFound = true
            return
        }
        searchOffset = NSMaxRange(match)
        lastSearchMatch = match
        navigate(to: match.location)
    }

    // MARK: - 目录浮层

    private func chapterOverlay() -> some View {
        MacEPUBChapterSidebar(
            bookID: book.id,
            revision: chapterRevision,
            chapters: chapters,
            activeChapterID: activeChapterID,
            isPresented: showChapterSidebar,
            onSelect: { offset in
                navigate(to: offset)
                showChapterSidebar = false
            }
        )
        .equatable()
        .frame(width: 260)
        .offset(
            x: showChapterSidebar ? 0 : -272
        )
        .opacity(
            showChapterSidebar ? 1 : 0
        )
        .allowsHitTesting(showChapterSidebar)
        .accessibilityHidden(!showChapterSidebar)
        .animation(
            .easeInOut(duration: 0.22),
            value: showChapterSidebar
        )
    }

    // MARK: - 书名栏：章节 / 字体大小 / 阅读效果 / 搜索 / 进度

    // 章节标题本身就是目录开关，不再显示独立侧边栏按钮。
    private func titlebarChapterButton() -> some View {
        Button {
            showChapterSidebar.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "list.bullet")
                    .foregroundStyle(showChapterSidebar ? Color.accentColor : Color.secondary)

                Text(displayedChapterTitle)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 14, weight: .medium))
            .padding(.horizontal, 6)
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(activeChapterTitle)\n点击显示或隐藏章节目录")
        .accessibilityLabel("当前章节：\(activeChapterTitle)，打开目录")
    }

    // 字号数字与主题入口合并，保留原有字体滑轨弹窗。
    private func titlebarTypographyButton() -> some View {
        Button {
            showTypographyPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "textformat.size")
                    .font(.system(size: 15))
                Text("\(Int(fontSize))")
                    .monospacedDigit()
                    .font(.system(size: 14, weight: .medium))
            }
            .frame(minWidth: 56, minHeight: 30)
        }
        .help("字体大小 \(Int(fontSize)) · 主题与字体设置")
        .popover(
            isPresented: $showTypographyPopover,
            arrowEdge: .bottom
        ) {
            typographyPanel()
        }
    }

    // TXT 仍保留滚动/淡入淡出切换；EPUB 仅保留原书版式，不再显示无意义的版式选项。
    private func titlebarModePicker() -> some View {
        Menu {
            ForEach(MacEPUBReadingMode.allCases) { mode in
                Button { readingModeRaw = mode.rawValue } label: {
                    Label(mode.rawValue, systemImage: readingMode == mode ? "checkmark.circle.fill" : "circle")
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: readingMode == .scroll ? "scroll" : "square.on.square")
                Text(readingMode.rawValue)
            }
            .font(.system(size: 14))
        }
        .frame(width: 95, height: 30)
        .help("TXT 阅读方式")
    }

    // 放大镜在搜索框内部；使用动态文本背景、明确的描边与焦点高亮。
    private func titlebarSearch(_ document: EPUBParser.Document) -> some View {
        HStack(spacing: 5) {
            Button {
                showSearchResults = true
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(
                        searchText.isEmpty ? Color.primary.opacity(0.8) : Color.accentColor
                    )
            }
            .buttonStyle(.plain)
            .help("显示搜索结果")

            TextField("搜索", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(.primary)
                .focused($searchFocused)
                .onSubmit { showSearchResults = true }

        }
        .padding(.horizontal, 8)
        .frame(width: 140, height: 30)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    searchFocused ? Color.accentColor : Color.primary.opacity(0.28),
                    lineWidth: searchFocused ? 1.5 : 1
                )
        }
        .accessibilityLabel("全文搜索")
    }

    // MARK: - 书名栏 Azure 朗读（搜索之后，进度之前）

    private func titlebarSpeechControls(
        _ document: EPUBParser.Document
    ) -> some View {
        HStack(spacing: 5) {
            Button {
                switch speech.phase {
                case .idle:
                    // 让播放引擎只读取一次钥匙串，避免重复弹出授权框。
                    startSpeech(at: currentOffset, document: document)
                case .loading:
                    speech.stop()
                case .playing:
                    speech.pause()
                case .paused:
                    speech.resume()
                }
            } label: {
                Image(systemName: speechButtonIcon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .help(speechButtonHelp)

            Button {
                speechSettingsMessage = nil
                speechKeyDraft = ""
                showSpeechSettings.toggle()
            } label: {
                Image(systemName: "waveform")
                    .font(.system(size: 15))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .help("微软语音、语速及 Azure 密钥")
            .popover(isPresented: $showSpeechSettings, arrowEdge: .bottom) {
                speechSettingsPanel()
            }
        }
    }

    private func startSpeech(at offset: Int, document: EPUBParser.Document) {
        // 不在界面层预读密钥；MacAzureSpeechPlayer.start() 统一读取。
        followsSpeechPosition = true
        speechSessionID = UUID()
        let safeOffset = max(0, min(offset, (document.text as NSString).length))
        saveReadingPosition(safeOffset)
        speech.start(
            source: document.text as NSString,
            offset: safeOffset,
            region: speechRegion,
            voice: speechVoiceID,
            rate: speechRate
        )
    }

    private var speechButtonIcon: String {
        switch speech.phase {
        case .idle: return "play.fill"
        case .loading: return "hourglass"
        case .playing: return "pause.fill"
        case .paused: return "play.fill"
        }
    }

    private var speechButtonHelp: String {
        switch speech.phase {
        case .idle: return "从当前阅读位置开始 Azure 朗读"
        case .loading: return "正在获取语音，点击取消"
        case .playing: return "立即暂停"
        case .paused: return "继续朗读"
        }
    }

    private func speechSettingsPanel() -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("朗读设置")
                .font(.system(size: 15, weight: .semibold))

            Picker("音色", selection: $speechVoiceID) {
                ForEach(MacAzureVoices.all) { voice in
                    Text("\(voice.name) · \(voice.group)").tag(voice.id)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("语速")
                    Spacer()
                    Text(String(format: "%.2fx", speechRate))
                        .monospacedDigit()
                }
                Slider(value: $speechRate, in: 1.0...1.5, step: 0.05) { editing in
                    if !editing && speech.isActive {
                        speech.restart(voice: speechVoiceID, rate: speechRate)
                    }
                }
            }

            HStack {
                Text("朗读缓存 384 MB + 试听缓存 8 MB（最多保留 30 天）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button("清除缓存") {
                    speechTestTask?.cancel()
                    speechTestTask = nil
                    speechTestAudio?.stop()
                    speechTestAudio = nil
                    Task { @MainActor in
                        do {
                            try await MacAzureAudioCache.clearAll()
                            speechSettingsMessage = "朗读与试听缓存已清除"
                        } catch {
                            speechSettingsMessage = "清除缓存失败：\(error.localizedDescription)"
                        }
                    }
                }
                .disabled(speech.isActive)
                .help("朗读停止时可清除朗读与试听缓存，并停止当前试听")
            }

            Divider()

            Text("资源区域")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("例如 northcentralus", text: $speechRegion)
                .textFieldStyle(.roundedBorder)

            SecureField("Azure Speech 密钥（留空则不修改）", text: $speechKeyDraft)
                .textFieldStyle(.roundedBorder)

            HStack {
                // SwiftUI 的 body 可能频繁重算，绝不能在此读取钥匙串。
                Text("密钥由 macOS 钥匙串管理")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("保存密钥") {
                    if MacAzureSpeechKeychain.save(speechKeyDraft) {
                        speechKeyDraft = ""
                        speechSettingsMessage = "密钥已保存"
                    } else {
                        speechSettingsMessage = "保存失败，请检查密钥或钥匙串权限"
                    }
                }
                .disabled(speechKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            HStack {
                Button("试听当前音色") {
                    testAzureVoice()
                }
                .disabled(speechTestTask != nil)
                Spacer()
                if speechTestTask != nil {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if let speechSettingsMessage {
                Text(speechSettingsMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        }
        .padding(16)
        .frame(width: 320)
    }

    // 在朗读设置中使用 Microsoft Speech SDK 合成一段短语音。
    private func testAzureVoice() {
        speechTestTask?.cancel()
        speechTestAudio?.stop()
        speechSettingsMessage = "正在准备试听…"

        speechTestTask = Task { @MainActor in
            defer { if !Task.isCancelled { speechTestTask = nil } }
            do {
                let phrase = "你好，我是\(MacAzureVoices.name(for: speechVoiceID))。"
                let region = speechRegion.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let voice = speechVoiceID
                let rate = speechRate
                let data = try await MacAzureAudioCache.voicePreviews.preview(
                    region: region, voice: voice, rate: rate, text: phrase
                ) {
                    guard let key = MacAzureSpeechKeychain.load() else {
                        throw NSError(domain: "ReaderMac.VoicePreview", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "请先保存 Azure Speech 密钥"])
                    }
                    speechSettingsMessage = "正在请求 Azure 试听…"
                    return try await MacAzureSpeechAPI.synthesize(
                        text: phrase, key: key, region: region, voice: voice, rate: rate)
                }
                try Task.checkCancellation()
                let player = try AVAudioPlayer(data: data)
                guard player.prepareToPlay(), player.play() else {
                    speechSettingsMessage = "Azure 已返回数据，但 macOS 播放失败"
                    return
                }
                speechTestAudio = player
                speechSettingsMessage = "试听正在播放"
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                speechSettingsMessage = error.localizedDescription
            }
        }
    }

    // 当前阅读进度位于 macOS 标题栏中央（.principal）。
    private func titlebarProgress() -> some View {
        HStack(spacing: 8) {
            Text(progressText)
                .font(.system(size: 13, weight: .medium))
                .monospacedDigit()
                .frame(width: 60, alignment: .trailing)

            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .frame(width: 90)
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("全文阅读进度 \(progressText)")
    }

    private func typographyPanel() -> some View {
        VStack(alignment: .leading, spacing: 17) {
            Text("主题与字体")
                .font(.system(size: 15, weight: .semibold))

            VStack(alignment: .leading, spacing: 7) {
                Text("字体大小")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                MacEPUBFontSizeTrack(value: fontSize) { newValue in
                    setFontSize(newValue)
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("阅读主题")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                Picker("阅读主题", selection: $themeRaw) {
                    ForEach(MacEPUBReaderTheme.allCases) { theme in
                        Text(theme.rawValue).tag(theme.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
        }
        .padding(17)
        .frame(width: 284)
    }

    // MARK: - 当前章节查找

    // chapters 按 UTF-16 偏移排序。
    private func chapterID(at offset: Int) -> Int? {
        guard !chapters.isEmpty else {
            return nil
        }

        var low = 0
        var high = chapters.count

        while low < high {
            let middle = low + (high - low) / 2

            if chapters[middle].offset <= offset {
                low = middle + 1
            } else {
                high = middle
            }
        }

        guard low > 0 else {
            return nil
        }

        return chapters[low - 1].id
    }

    // MARK: - 目录与搜索跳转

    private func navigate(to offset: Int, preservingSpeech: Bool = false) {
        guard document != nil else {
            return
        }
        followsSpeechPosition = false
        // Chapter browsing changes only the viewport; the original audio session continues.
        // Search/bookmark jumps retain their existing explicit stop behavior.
        if !preservingSpeech && speech.isActive { speech.stop() }

        let safeOffset = min(
            max(0, offset),
            documentLength
        )

        currentOffset = safeOffset
        activeChapterID = chapterID(at: safeOffset)
        lastHistoryWrite = Date()
        lastHistoryOffset = safeOffset

        UserDefaults.standard.set(
            safeOffset,
            forKey: historyKey
        )

        jump = MacTextJump(
            offset: safeOffset
        )
    }

    // MARK: - 保存阅读位置

    private func saveReadingPosition(_ offset: Int) {
        guard document != nil, documentLength > 0 else { return }

        let safe = min(max(0, offset), documentLength)
        if currentOffset != safe {
            currentOffset = safe
            // 仅在进度改变至少 0.5% 时更新后台快照，避免每次滚动都通知菜单栏。
            if abs(progress - playbackHub.progress) >= 0.005 { syncPlaybackStatus() }
        }

        let chapter = chapterID(at: safe)
        if activeChapterID != chapter { activeChapterID = chapter }

        // UI 在正文采样时立即更新，磁盘写入单独限频。
        // 最后的值由 onDisappear 补存，防止高频滚动刷写偏好设置。
        let now = Date()
        let elapsed = now.timeIntervalSince(lastHistoryWrite)
        let moved = lastHistoryOffset < 0 || abs(safe - lastHistoryOffset) >= 32
        if elapsed >= 0.6 || (moved && elapsed >= 0.25) {
            UserDefaults.standard.set(safe, forKey: historyKey)
            saveEPUBLocator(safe)
            lastHistoryWrite = now
            lastHistoryOffset = safe
            // 仅在存盘节流节点同步进度，不逐字/逐像素刷新菜单栏。
            syncPlaybackStatus()
        }
    }

    private func saveEPUBLocator(_ offset: Int) {
        guard let document, let digest = epubFileDigest,
              !document.spineRanges.isEmpty else { return }
        let mapper = ReaderEPUBLocatorMapper(document: document, digest: digest)
        if let last = ReaderEPUBLocationStore.latest(digest: digest),
           last.domPath != nil, abs(last.flatUTF16 - offset) <= 48 {
            // An accurate DOM path from WebKit takes precedence over approximate UTF-16 saves.
            return
        }
        ReaderEPUBLocationStore.save(mapper.locator(at: offset))
    }

    // MARK: - 字号调整（iOS 风格滑轨）

    private func setFontSize(_ size: CGFloat) {
        let next = min(32, max(12, size.rounded()))
        guard next != fontSize else { return }

        // 不重新生成 jump：旧跳转事件可能来自上一次目录/搜索操作。
        // 文本视图在更新字体前自行抓取“当前屏幕顶部字符 + 相对 Y 位置”，
        // 排版完成后依锚点恢复，而不是读取可能滞后的 UserDefaults。
        fontSize = next
        UserDefaults.standard.set(Double(next), forKey: fontKey)
    }

    // MARK: - 全文搜索

    private func searchNext(
        in document: EPUBParser.Document
    ) {
        let keyword = searchText.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !keyword.isEmpty else {
            return
        }

        let content = document.text as NSString

        let start = min(
            max(0, searchOffset),
            content.length
        )

        var found = content.range(
            of: keyword,
            options: [.caseInsensitive],
            range: NSRange(
                location: start,
                length: content.length - start
            )
        )

        // 搜索到结尾后从开头继续。
        if found.location == NSNotFound {
            found = content.range(
                of: keyword,
                options: [.caseInsensitive]
            )
        }

        guard found.location != NSNotFound else {
            showSearchNotFound = true
            return
        }

        searchOffset = NSMaxRange(found)
        lastSearchMatch = found
        navigate(to: found.location)
    }

    // MARK: - EPUB 加载

    private func loadBook() async {
        speech.stop()
        isLoading = true
        errorMessage = nil
        document = nil
        epubResources = nil
        loadingCover = nil
        chapters = []
        documentLength = 0
        jump = nil
        pageCommand = nil
        showChapterSidebar = false

        let started = ProcessInfo.processInfo.systemUptime

        do {
            // TXT 解码与目录索引在后台完成，不再为全文创建大量 SwiftUI Text。
            // EPUB 保持原有解析及缓存逻辑；只有 EPUB 建立 spine 定位指纹。
            let loaded: EPUBParser.Document
            let digest: String?
            if book.fileType == "txt" {
                loaded = try await MacTXTService.shared.load(from: url).document
                digest = nil
            } else {
                let source = url
                let preview = try await Task.detached(priority: .userInitiated) {
                    let resources = try MacEPUBResources.acquire(source)
                    return (resources, try? MacEPUBCover.read(resources: resources))
                }.value
                try Task.checkCancellation()
                epubResources = preview.0
                loadingCover = preview.1.flatMap { NSImage(data: $0) }
                let box = try await MacEPUBService.shared.load(from: url)
                try Task.checkCancellation()
                epubResources = box.resources
                loaded = box.document
                try Task.checkCancellation()
                digest = try? await Task.detached(priority: .utility) {
                    try ReaderEPUBLocatorMapper.digest(for: url)
                }.value
            }
            try Task.checkCancellation()
            let total = (loaded.text as NSString).length

            // 单独构建目录，避免复杂链式表达式
            // 触发 Swift 编译器类型推断超时。
            var parsedChapters: [MacEPUBChapter] = []

            parsedChapters.reserveCapacity(
                loaded.headings.count
            )

            for (index, heading) in loaded.headings.enumerated() {
                let safeOffset = min(
                    max(0, heading.offset),
                    total
                )

                let chapter = MacEPUBChapter(
                    id: index,
                    title: heading.title,
                    offset: safeOffset,
                    level: heading.level
                )

                parsedChapters.append(chapter)
            }

            parsedChapters.sort { first, second in
                if first.offset != second.offset {
                    return first.offset < second.offset
                }
                return first.id < second.id
            }

            // 恢复阅读设置。
            let defaults = UserDefaults.standard

            let storedFont = defaults.double(
                forKey: fontKey
            )

            let storedOffset = defaults.integer(
                forKey: historyKey
            )

            let localLocatorOffset: Int? = digest.flatMap { fingerprint -> Int? in
                guard let stored = ReaderEPUBLocationStore.latest(digest: fingerprint) else { return nil }
                return ReaderEPUBLocatorMapper(document: loaded, digest: fingerprint).resolve(stored)?.offset
            }
            let restoredOffset = min(
                max(0, localLocatorOffset ?? storedOffset),
                total
            )

            let restoredFont: CGFloat

            if storedFont > 0 {
                restoredFont = min(
                    32,
                    max(12, CGFloat(storedFont))
                )
            } else {
                restoredFont = 18
            }

            // 安装解析数据。
            fontSize = restoredFont
            documentLength = total

            chapters = parsedChapters
            chapterRevision = UUID()

            currentOffset = restoredOffset
            activeChapterID = chapterID(
                at: restoredOffset
            )

            searchOffset = restoredOffset
            lastSearchMatch = nil
            lastHistoryWrite = Date()
            lastHistoryOffset = restoredOffset

            document = loaded
            epubFileDigest = digest
            syncPlaybackStatus()

            jump = MacTextJump(
                offset: restoredOffset
            )

            isLoading = false

            #if DEBUG
            let elapsed = ProcessInfo
                .processInfo
                .systemUptime - started

            print(
                String(
                    format:
                        "[ReaderMac] EPUB 读取及目录准备：%.2f 秒",
                    elapsed
                )
            )
            #endif

        } catch is CancellationError {
            return

        } catch {
            guard !Task.isCancelled else {
                return
            }

            errorMessage = error.localizedDescription
            isLoading = false
        }
    }
}

// MARK: - 数字显示在滑块内的字体尺寸轨道，无两侧 A 按钮
private struct MacEPUBFontSizeTrack: View {
    let value: CGFloat
    let onChange: (CGFloat) -> Void

    var body: some View {
        GeometryReader { geometry in
            let knobWidth: CGFloat = 38
            let travel = max(1, geometry.size.width - knobWidth)
            let fraction = min(1, max(0, (value - 12) / 20))

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.18))
                    .frame(height: 5)

                Capsule()
                    .fill(Color.primary.opacity(0.62))
                    .frame(width: knobWidth / 2 + travel * fraction, height: 5)

                Text("\(Int(value))")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .frame(width: knobWidth, height: 29)
                    .background(.regularMaterial, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(Color.secondary.opacity(0.25))
                    }
                    .offset(x: travel * fraction)
            }
            .frame(height: 31)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { gesture in
                    let normalized = min(1, max(0,
                        (gesture.location.x - knobWidth / 2) / travel
                    ))
                    let newSize = CGFloat((12 + 20 * normalized).rounded())
                    if newSize != value { onChange(newSize) }
                }
            )
        }
        .frame(height: 32)
        .accessibilityLabel("字体大小")
        .accessibilityValue("\(Int(value))")
    }
}

// MARK: - AppKit 原生右对齐标题栏附件（macOS 15）
// 不再通过枚举 / 修改 NSToolbar.items 来插入 .flexibleSpace：
// SwiftUI 会因滚动、播放状态等重建自己的 toolbar 项，重排不可控。
// NSTitlebarAccessoryViewController(layoutAttribute: .right) 由 NSWindow
// 独立管理并始终靠右，左侧 navigation 工具栏保持原样。
@MainActor
private struct ReaderMacRightTitlebarAccessory: NSViewRepresentable {
    let content: AnyView
    let revision: String
    let width: CGFloat
    let onWindowWidthChange: (CGFloat) -> Void

    final class WindowProbe: NSView {
        var didMove: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            didMove?(window)
        }
    }

    @MainActor
    final class Coordinator {
        private weak var installedWindow: NSWindow?
        private weak var requestedWindow: NSWindow?
        private var controller: NSTitlebarAccessoryViewController?
        private var hosting: NSHostingView<AnyView>?
        private var container: NSView?
        private var resizeObserver: NSObjectProtocol?
        private var latestContent: AnyView?
        private var lastContentRevision: String?
        private var width: CGFloat = 420
        private var onResizeCallback: ((CGFloat) -> Void)?
        private var scheduled = false

        func update(content: AnyView, revision: String, width: CGFloat,
                    onResize: @escaping (CGFloat) -> Void, window: NSWindow?) {
            latestContent = content
            onResizeCallback = onResize

            // 不让阅读位置和滚动事件反复重建窗口的原生标题栏。
            if lastContentRevision != revision {
                lastContentRevision = revision
                hosting?.rootView = content
            }
            if abs(self.width - width) > 0.5 {
                self.width = width
                resizeAccessory()
            }
            schedule(window)
        }

        private func resizeAccessory() {
            guard let container, abs(container.frame.width - width) > 0.5 else { return }
            // 仅在 420/292/180 等布局档位切换时才更改 AppKit 尺寸。
            container.setFrameSize(NSSize(width: width, height: 34))
        }

        func schedule(_ window: NSWindow?) {
            // viewDidMoveToWindow 的短暂 nil 不应该卸载现有附件。
            guard let window else { return }
            requestedWindow = window
            if installedWindow === window, let controller,
               window.titlebarAccessoryViewControllers.contains(where: { $0 === controller }) {
                return
            }
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                self.reconcile(self.requestedWindow)
            }
        }

        private func reconcile(_ window: NSWindow?) {
            if let window, installedWindow === window, let controller,
               window.titlebarAccessoryViewControllers.contains(where: { $0 === controller }) {
                return
            }
            remove()
            guard let window, let latestContent else { return }
            // 不从 AppKit 附件修改 titleVisibility：系统标题已由根视图
            // .toolbar(removing: .title) 移除，避免不同代码路径争夺标题栏状态。
            let host = NSHostingView(rootView: latestContent)
            host.translatesAutoresizingMaskIntoConstraints = false
            let holder = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 34))
            holder.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
                host.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
                host.heightAnchor.constraint(equalToConstant: 34)
            ])
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = .right
            accessory.view = holder
            window.addTitlebarAccessoryViewController(accessory)
            installedWindow = window
            controller = accessory
            container = holder
            hosting = host
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification, object: window, queue: .main
            ) { [weak self] notification in
                // The observer is explicitly delivered on the main queue.
                MainActor.assumeIsolated {
                    guard let self, let changed = notification.object as? NSWindow else { return }
                    self.onResizeCallback?(changed.frame.width)
                }
            }
            onResizeCallback?(window.frame.width)
        }

        private func remove() {
            if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
            resizeObserver = nil
            if let installedWindow, let controller,
               let index = installedWindow.titlebarAccessoryViewControllers.firstIndex(where: { $0 === controller }) {
                installedWindow.removeTitlebarAccessoryViewController(at: index)
            }
            controller = nil
            hosting = nil
            container = nil
            installedWindow = nil
        }

        func dismantle() {
            onResizeCallback = nil
            requestedWindow = nil
            latestContent = nil
            remove()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> WindowProbe {
        let view = WindowProbe(frame: .zero)
        let coordinator = context.coordinator
        view.didMove = { [weak coordinator] in coordinator?.schedule($0) }
        return view
    }
    func updateNSView(_ view: WindowProbe, context: Context) {
        context.coordinator.update(content: content, revision: revision, width: width,
                                   onResize: onWindowWidthChange, window: view.window)
    }
    static func dismantleNSView(_ view: WindowProbe, coordinator: Coordinator) {
        view.didMove = nil
        coordinator.dismantle()
    }
}
