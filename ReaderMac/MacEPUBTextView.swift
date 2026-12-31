
import SwiftUI
import AppKit
import QuartzCore

// MARK: - 阅读位置跳转命令

struct MacTextJump: Equatable {
    let id = UUID()
    let offset: Int
}

// MARK: - macOS 有界 TextKit EPUB 阅读组件

struct MacEPUBTextView: NSViewRepresentable {

    let document: EPUBParser.Document
    let bookID: UUID
    let fontSize: CGFloat
    let typeface: MacEPUBTypeface
    let darkMode: Bool
    let jump: MacTextJump?
    let readingMode: MacEPUBReadingMode
    let pageCommand: MacEPUBPageCommand?
    let speechRange: NSRange?
    let onSpeechStart: (Int) -> Void
    let onReadingPosition: (Int) -> Void

    // 仅布局当前有界文本。缩小窗口降低实时窗口缩放时 TextKit 同步重排成本。
    private static let windowLength = 26_000

    // 当前文字前方预留的窗口内容。
    private static let leadingBuffer = 6_500

    // 距离窗口边缘时加载相邻内容。
    private static let edgeThreshold = 2_400

    // MARK: - Coordinator

    var onManualScroll: () -> Void = {}

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    // MARK: - 创建原生滚动视图

    func makeNSView(
        context: Context
    ) -> MacEPUBModeScrollView {

        let scroll = MacEPUBModeScrollView()
        scroll.appearance = NSAppearance(named: darkMode ? .darkAqua : .aqua)
        scroll.backgroundColor = darkMode
            ? NSColor(calibratedRed: 0.145, green: 0.149, blue: 0.161, alpha: 1)
            : .white

        scroll.readingMode = readingMode
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .none
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        scroll.verticalScrollElasticity =
            readingMode.isPaged ? .none : .automatic

        let editor = MacEPUBInteractionTextView(
            usingTextLayoutManager: false
        )

        editor.isEditable = false
        editor.isSelectable = true
        editor.isRichText = true
        editor.drawsBackground = false
        editor.appearance = scroll.appearance

        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        // 宽度只由外层 NSScrollView 的 layout 决定，防止系统自动拉伸
        // 和手动设置 containerSize 互相竞争，引起断行宽度不一致。
        editor.autoresizingMask = []

        // NSTextView 初始宽度不能为 0，否则首次全文排版的换行会错误。
        let initialWidth = max(1, scroll.contentSize.width)
        editor.frame = NSRect(
            x: 0, y: 0,
            width: initialWidth,
            height: max(1, scroll.contentSize.height)
        )

        editor.minSize = NSSize(
            width: 0,
            height: scroll.contentSize.height
        )

        editor.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )

        editor.textContainerInset = NSSize(
            width: 28,
            height: 34
        )

        editor.textContainer?.widthTracksTextView = true

        editor.textContainer?.containerSize = NSSize(
            width: max(1, initialWidth - editor.textContainerInset.width * 2),
            height: CGFloat.greatestFiniteMagnitude
        )

        // 透明度动画仅作用于已有文本视图。
        editor.wantsLayer = true

        scroll.documentView = editor

        scroll.contentView
            .postsBoundsChangedNotifications = true

        let coordinator = context.coordinator

        coordinator.owner = self
        coordinator.textView = editor
        coordinator.scrollView = scroll
        editor.delegate = coordinator
        editor.onStartReadingAtLocalOffset = { [weak coordinator] localOffset, paragraph in
            coordinator?.startReadingAtLocalOffset(localOffset, paragraph: paragraph)
        }

        scroll.onPageRequest = { [weak coordinator] direction in
            coordinator?.turnPage(direction)
        }
        // 物理滚动事件优先于任何尚未执行的异步恢复定位。
        scroll.onUserScroll = { [weak coordinator] in
            coordinator?.noteUserScroll()
        }
        scroll.onViewportWidthChange = { [weak coordinator] in
            coordinator?.handleViewportWidthChange()
        }

        coordinator.observer =
            NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scroll.contentView,
                queue: .main
            ) { [weak coordinator] _ in
                coordinator?.capturePosition()
            }

        return scroll
    }

    // MARK: - 更新视图

    func updateNSView(
        _ scroll: MacEPUBModeScrollView,
        context: Context
    ) {
        let coordinator = context.coordinator
        coordinator.owner = self
        let themeChanged = coordinator.loadedDarkMode != darkMode
        if themeChanged {
            scroll.appearance = NSAppearance(named: darkMode ? .darkAqua : .aqua)
            scroll.backgroundColor = darkMode
                ? NSColor(calibratedRed: 0.145, green: 0.149, blue: 0.161, alpha: 1)
                : .white
            coordinator.textView?.appearance = scroll.appearance
            coordinator.loadedDarkMode = darkMode
        }

        // 模式切换不重建 NSTextView。
        if scroll.readingMode != readingMode {
            scroll.readingMode = readingMode

            scroll.verticalScrollElasticity =
                readingMode.isPaged ? .none : .automatic

            coordinator.readingModeDidChange()
        }

        let bookChanged = coordinator.loadedBookID != bookID
        let fontChanged = coordinator.loadedFontSize != fontSize
        let typefaceChanged = coordinator.loadedTypeface != typeface

        // 在更新字体前、仍为旧布局时读取真实的可见文字锚点。
        // 不能简单沿用 jump 或历史缓存，否则刚滚动的阅读位置会回跳。
        let previousAnchor: Coordinator.ViewportAnchor?
        if !bookChanged && (fontChanged || typefaceChanged || themeChanged) {
            previousAnchor = coordinator.snapshotViewport()
        } else {
            previousAnchor = nil
        }

        if bookChanged {
            coordinator.loadedBookID = bookID

            // 全书 String 只在切换书籍时转换一次。
            coordinator.fullText = document.text as NSString

            // 建立样式索引。
            coordinator.prepareStyles(
                document.styles
            )

            coordinator.windowCache.removeAll()
            coordinator.resetPositionSampling()

            coordinator.lastGlobalOffset =
                jump?.offset ?? 0

            coordinator.lastPageCommandID =
                pageCommand?.id
        }

        if bookChanged || fontChanged || typefaceChanged || themeChanged {
            coordinator.cancelPageAnimation()
            coordinator.loadedFontSize = fontSize
            coordinator.loadedTypeface = typeface
            if typefaceChanged || themeChanged { coordinator.windowCache.removeAll() }
            coordinator.lastJumpID = jump?.id

            let target: Int
            let viewportY: CGFloat
            if bookChanged {
                target = jump?.offset ?? 0
                viewportY = 10
            } else if let anchor = previousAnchor {
                target = anchor.globalOffset
                viewportY = anchor.yWithinViewport
            } else {
                target = coordinator.lastGlobalOffset
                viewportY = 10
            }

            coordinator.reloadWindow(
                around: target,
                viewportY: viewportY
            )
            return
        }

        // 朗读仅增加临时背景色：不重建富文本，也不改变缓存坐标。
        coordinator.updateSpeechHighlight(speechRange)

        // 处理目录、搜索及历史位置跳转。
        if let jump,
           coordinator.lastJumpID != jump.id {

            coordinator.lastJumpID = jump.id
            coordinator.goTo(jump.offset)
        }

        // 处理工具栏上一页、下一页。
        if let pageCommand,
           coordinator.lastPageCommandID != pageCommand.id {

            coordinator.lastPageCommandID = pageCommand.id
            coordinator.turnPage(pageCommand.direction)
        }
    }

    // MARK: - 清理

    static func dismantleNSView(
        _ scroll: MacEPUBModeScrollView,
        coordinator: Coordinator
    ) {
        coordinator.invalidateNavigation()

        if let observer = coordinator.observer {
            NotificationCenter.default.removeObserver(
                observer
            )
        }

        coordinator.pendingSave?.cancel()
        coordinator.pendingWidthRestore?.cancel()
        coordinator.cancelPendingWindowShift()
        coordinator.windowCache.removeAll()

        scroll.onPageRequest = nil
        scroll.onUserScroll = nil
        scroll.onViewportWidthChange = nil
        coordinator.owner = nil
        (coordinator.textView as? MacEPUBInteractionTextView)?.onStartReadingAtLocalOffset = nil
        coordinator.textView?.delegate = nil
        coordinator.textView = nil
        coordinator.scrollView = nil
    }

    // MARK: - 生成当前窗口富文本

    private func makeAttributedWindow(
        fullText: NSString,
        range: NSRange,
        styles: [EPUBParser.StyleRange],
        startIndex: Int
    ) -> NSAttributedString {

        let content = fullText.substring(
            with: range
        )

        let bodyFont = makeFont(size: fontSize)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = fontSize * 0.23
        paragraph.paragraphSpacing = fontSize * 0.38
        paragraph.firstLineHeadIndent = fontSize * 2

        let result = NSMutableAttributedString(
            string: content,
            attributes: [
                .font: bodyFont,
                .foregroundColor: NSColor.textColor,
                .paragraphStyle: paragraph
            ]
        )

        let windowEnd = NSMaxRange(range)

        guard startIndex < styles.count else {
            return result
        }

        // 仅处理与当前窗口相交的样式。
        for index in startIndex..<styles.count {

            let style = styles[index]

            if style.offset >= windowEnd {
                break
            }

            guard style.offset >= 0,
                  style.length > 0,
                  style.offset <= fullText.length,
                  style.length <=
                    fullText.length - style.offset
            else {
                continue
            }

            let sourceRange = NSRange(
                location: style.offset,
                length: style.length
            )

            let overlap = NSIntersectionRange(
                sourceRange,
                range
            )

            guard overlap.length > 0 else {
                continue
            }

            let localRange = NSRange(
                location: overlap.location
                    - range.location,
                length: overlap.length
            )

            switch style.kind {

            case "partTitle":
                applyHeading(to: result, range: localRange,
                             paragraph: paragraph, scale: 1.45,
                             spacingAfter: 0.4)

            case "partName":
                applyHeading(to: result, range: localRange,
                             paragraph: paragraph, scale: 1.65,
                             spacingAfter: 1.4)

            case "chapterBadge":
                applyHeading(to: result, range: localRange,
                             paragraph: paragraph, scale: 0.70,
                             spacingAfter: 0.15)
                result.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: localRange)

            case "chapterNumber":
                applyHeading(to: result, range: localRange,
                             paragraph: paragraph, scale: 1.26,
                             spacingAfter: 0.25)

            case "chapterName":
                applyHeading(to: result, range: localRange,
                             paragraph: paragraph, scale: 1.43,
                             spacingAfter: 1.2)

            case "chapter", "chapterTitle", "volumeTitle":
                applyHeading(to: result, range: localRange,
                             paragraph: paragraph, scale: 1.28,
                             spacingAfter: 0.9)

            case "introduction":
                let intro = paragraph.mutableCopy()
                    as! NSMutableParagraphStyle

                intro.firstLineHeadIndent = 0
                intro.paragraphSpacing =
                    fontSize * 0.5

                result.addAttributes([
                    .font: makeFont(size: fontSize * 1.04, bold: true),
                    .paragraphStyle: intro
                ], range: localRange)

            case "centered":
                let centered = paragraph.mutableCopy()
                    as! NSMutableParagraphStyle

                centered.firstLineHeadIndent = 0
                centered.alignment = .center

                result.addAttribute(
                    .paragraphStyle,
                    value: centered,
                    range: localRange
                )

            case "emphasized":
                result.addAttribute(
                    .font,
                    value: makeFont(size: fontSize, bold: true),
                    range: localRange
                )

            case "link":
                let linkParagraph = paragraph.mutableCopy() as! NSMutableParagraphStyle
                linkParagraph.firstLineHeadIndent = 0
                result.addAttribute(.paragraphStyle, value: linkParagraph, range: localRange)
                if let target = style.destination,
                   target >= 0, target < fullText.length,
                   let url = URL(string: "reader-offset://\(target)") {
                    result.addAttribute(.link, value: url, range: localRange)
                }
                result.addAttribute(
                    .foregroundColor,
                    value: NSColor.systemBlue,
                    range: localRange
                )

            default:
                break
            }
        }

        return result
    }

    // MARK: - 标题样式

    private func applyHeading(
        to result: NSMutableAttributedString,
        range: NSRange,
        paragraph: NSParagraphStyle,
        scale: CGFloat,
        spacingAfter: CGFloat
    ) {
        let headingParagraph =
            paragraph.mutableCopy()
            as! NSMutableParagraphStyle

        headingParagraph.firstLineHeadIndent = 0
        headingParagraph.alignment = .center
        headingParagraph.paragraphSpacing =
            fontSize * spacingAfter

        result.addAttributes([
            .font: makeFont(size: fontSize * scale, bold: true),
            .paragraphStyle: headingParagraph
        ], range: range)
    }

    // 仅为 Mac 端提供中文书籍字体选择，不影响 EPUBParser 中的样式区间。
    private func makeFont(size: CGFloat, bold: Bool = false) -> NSFont {
        switch typeface {
        case .system:
            return bold
                ? NSFont.boldSystemFont(ofSize: size)
                : NSFont.systemFont(ofSize: size)
        case .songti:
            return NSFont(
                name: bold ? "Songti SC Bold" : "Songti SC",
                size: size
            ) ?? NSFont(name: "Songti SC", size: size)
                ?? (bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size))
        case .heiti:
            return NSFont(
                name: bold ? "PingFang SC Semibold" : "PingFang SC",
                size: size
            ) ?? NSFont(name: "PingFang SC", size: size)
                ?? (bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size))
        }
    }

    // MARK: - 最近窗口缓存

    final class WindowCache {

        private struct Key: Hashable {
            let start: Int
            let length: Int
            let font100: Int
        }

        private let capacity = 3

        private var values:
            [Key: NSAttributedString] = [:]

        private var order: [Key] = []

        private func makeKey(
            range: NSRange,
            fontSize: CGFloat
        ) -> Key {
            Key(
                start: range.location,
                length: range.length,
                font100: Int(
                    (Double(fontSize) * 100).rounded()
                )
            )
        }

        func get(
            range: NSRange,
            fontSize: CGFloat
        ) -> NSAttributedString? {

            let key = makeKey(
                range: range,
                fontSize: fontSize
            )

            guard let value = values[key] else {
                return nil
            }

            order.removeAll { $0 == key }
            order.append(key)

            return value
        }

        func put(
            _ value: NSAttributedString,
            range: NSRange,
            fontSize: CGFloat
        ) {
            let key = makeKey(
                range: range,
                fontSize: fontSize
            )

            values[key] = value

            order.removeAll { $0 == key }
            order.append(key)

            while order.count > capacity {
                let oldest = order.removeFirst()
                values.removeValue(forKey: oldest)
            }
        }

        func removeAll() {
            values.removeAll()
            order.removeAll()
        }
    }

    // MARK: - TextKit 协调器

    final class Coordinator: NSObject, NSTextViewDelegate {

        var owner: MacEPUBTextView?

        weak var textView: NSTextView?
        weak var scrollView: MacEPUBModeScrollView?

        var observer: NSObjectProtocol?
        var pendingSave: DispatchWorkItem?
        var pendingWidthRestore: DispatchWorkItem?
        private var lastPositionPublishedAt: TimeInterval = 0
        private var lastPositionPublishedOffset = -1

        struct ViewportAnchor {
            let globalOffset: Int
            let yWithinViewport: CGFloat
        }

        private var resizeAnchor: ViewportAnchor?

        var loadedBookID: UUID?
        var loadedFontSize: CGFloat?
        var loadedTypeface: MacEPUBTypeface?
        var loadedDarkMode: Bool?
        var lastJumpID: UUID?
        var lastPageCommandID: UUID?

        var fullText: NSString?

        var styles: [EPUBParser.StyleRange] = []

        // 前缀最大结束位置允许样式区间互相重叠，
        // 不假设每个 StyleRange 的 end 单调递增。
        private var prefixMaxEnds: [Int] = []

        let windowCache = WindowCache()

        var windowRange = NSRange(
            location: 0,
            length: 0
        )

        var lastGlobalOffset = 0

        var restoring = true
        var isPageTurning = false

        private var generation = 0
        private var pageGeneration = 0

        // 任何新的触控板/滚轮输入都会让旧的异步滚动任务失效。
        private var scrollEpoch: UInt64 = 0
        private var lastUserScrollAt: TimeInterval = 0
        private var lastWindowShiftAt: TimeInterval = 0
        private var pendingWindowShift: DispatchWorkItem?

        // MARK: - 采样重置与精确视口锚点

        // 目录、搜索、链接和拆卸统一使旧动画、缩放恢复与采样失效。
        func invalidateNavigation() {
            generation += 1
            resetPositionSampling()
            cancelPageAnimation()
        }

        func readingModeDidChange() {
            let pendingTarget = restoring ? lastGlobalOffset : nil
            invalidateNavigation()
            if let pendingTarget {
                restorePosition(pendingTarget)
            } else {
                let requestID = generation
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == requestID,
                          !self.restoring, let offset = self.visibleGlobalOffset() else { return }
                    self.publishPosition(offset, time: ProcessInfo.processInfo.systemUptime)
                }
            }
        }

        // 仅转换当前 4 万 UTF-16 窗口内的字符位置；禁止以窗口局部坐标朗读全文。
        func startReadingAtLocalOffset(_ local: Int, paragraph: Bool = false) {
            guard let fullText, owner != nil, windowRange.length > 0 else { return }
            let safeLocal = min(max(0, local), windowRange.length - 1)
            let global = min(windowRange.location + safeLocal, fullText.length)
            let start = paragraph ? ReaderParagraphRange.at(global, in: fullText)?.location : global
            guard let start else { return }
            // 推迟一次运行循环，避免 AppKit 鼠标事件处理中同步刷新 SwiftUI View。
            DispatchQueue.main.async { [weak self] in
                guard let self, let owner = self.owner else { return }
                owner.onSpeechStart(start)
            }
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, url.scheme == "reader-offset",
                  let offset = Int(url.host ?? ""), let fullText,
                  offset >= 0, offset < fullText.length else { return true }
            goTo(offset)
            return true
        }

        func cancelPendingWindowShift() {
            pendingWindowShift?.cancel()
            pendingWindowShift = nil
        }

        /// NSScrollView 接收物理滚动的第一时间调用（包括触控板惯性阶段）。
        /// 不能让先前的 `restorePosition` 在本次滚动之后重新夺回视口。
        func noteUserScroll() {
            owner?.onManualScroll()
            scrollEpoch &+= 1
            lastUserScrollAt = ProcessInfo.processInfo.systemUptime
            pendingSave?.cancel()
            pendingSave = nil
            cancelPendingWindowShift()
            // 之前安排的窗口缩放恢复，也不能在新滚动后执行。
            pendingWidthRestore?.cancel()
            pendingWidthRestore = nil
            resizeAnchor = nil

            if restoring {
                generation += 1
                restoring = false
            }

            // 即使已经滚到当前 4 万字符窗口顶/底，滚动位置不再变化，
            // 仍需在手势停止后检查能否接续加载相邻窗口。
            scheduleWindowShiftCheck()
        }

        func resetPositionSampling() {
            pendingSave?.cancel()
            pendingSave = nil
            pendingWidthRestore?.cancel()
            pendingWidthRestore = nil
            pendingWindowShift?.cancel()
            pendingWindowShift = nil
            resizeAnchor = nil
            scrollEpoch &+= 1
            lastUserScrollAt = 0
            lastWindowShiftAt = 0
            lastPositionPublishedAt = 0
            lastPositionPublishedOffset = -1
        }

        /// 直接使用文本容器坐标，避免屏幕坐标转换及估算布局带来的偏移。
        private func localCharacterRect(at localOffset: Int) -> NSRect? {
            guard let textView, let manager = textView.layoutManager,
                  let container = textView.textContainer,
                  manager.numberOfGlyphs > 0 else { return nil }
            let length = (textView.string as NSString).length
            let index = min(max(0, localOffset), max(0, length - 1))
            let glyph = manager.glyphIndexForCharacter(at: index)
            manager.ensureLayout(for: container)
            var rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            rect.origin.x += textView.textContainerOrigin.x
            rect.origin.y += textView.textContainerOrigin.y
            return rect
        }

        // 已有 4 万字符窗口，无需再依赖 TextKit 2 的全文高度估算。
        // 在换窗/重排时确定高度，避免滚动中估算校正反向移动视口。
        private func layoutWindow() {
            guard let textView, let scrollView,
                  let manager = textView.layoutManager,
                  let container = textView.textContainer else { return }
            scrollView.layoutSubtreeIfNeeded()
            manager.ensureLayout(for: container)
            let height = max(scrollView.contentView.bounds.height,
                manager.usedRect(for: container).maxY + textView.textContainerInset.height * 2)
            textView.setFrameSize(NSSize(width: textView.frame.width, height: height))
        }

        /// 当前首行在整本书中的 UTF-16 坐标 + 其相对可视区域顶部的 Y 偏移。
        func snapshotViewport() -> ViewportAnchor? {
            guard let textView, let fullText,
                  windowRange.length > 0 else { return nil }
            let visible = textView.visibleRect
            guard visible.width > 0, visible.height > 0 else { return nil }

            let point = NSPoint(
                x: visible.minX + textView.textContainerInset.width + 5,
                y: visible.minY + 10
            )
            let local = textView.characterIndexForInsertion(at: point)
            guard local != NSNotFound else { return nil }

            let global = min(
                max(0, windowRange.location + local),
                fullText.length
            )
            let characterY = localCharacterRect(at: local)?.minY
                ?? (visible.minY + 10)
            let relativeY = min(
                max(-40, characterY - visible.minY),
                visible.height
            )
            return ViewportAnchor(
                globalOffset: global,
                yWithinViewport: relativeY
            )
        }

        // MARK: 当前朗读片段临时高亮（不修改 NSTextStorage）
        private var lastSpeechRange: NSRange?
        private var lastSpeechLocalRange: NSRange?

        func updateSpeechHighlight(_ globalRange: NSRange?) {
            // Both the model's global range and the text window use UTF-16 positions.
            if lastSpeechRange == globalRange { return }
            guard let manager = textView?.layoutManager else { return }
            if let lastSpeechLocalRange {
                manager.removeTemporaryAttribute(
                    .backgroundColor, forCharacterRange: lastSpeechLocalRange
                )
                self.lastSpeechLocalRange = nil
            }
            lastSpeechRange = globalRange
            guard let globalRange else { return }
            let overlap = NSIntersectionRange(globalRange, windowRange)
            guard overlap.length > 0 else { return }
            let local = NSRange(
                location: overlap.location - windowRange.location,
                length: overlap.length
            )
            manager.addTemporaryAttribute(
                .backgroundColor,
                value: NSColor.systemYellow.withAlphaComponent(0.26),
                forCharacterRange: local
            )
            lastSpeechLocalRange = local
        }

        // MARK: 样式索引

        func prepareStyles(
            _ source: [EPUBParser.StyleRange]
        ) {
            styles = source.sorted {
                $0.offset < $1.offset
            }

            prefixMaxEnds.removeAll(
                keepingCapacity: true
            )

            prefixMaxEnds.reserveCapacity(
                styles.count
            )

            var maximumEnd = 0

            for style in styles {
                let end = style.offset
                    + max(0, style.length)

                maximumEnd = max(
                    maximumEnd,
                    end
                )

                prefixMaxEnds.append(
                    maximumEnd
                )
            }
        }

        // MARK: 查找首条可能重叠的样式

        private func firstOverlappingStyle(
            at offset: Int
        ) -> Int {
            var low = 0
            var high = prefixMaxEnds.count

            while low < high {
                let middle = low + (high - low) / 2

                if prefixMaxEnds[middle] <= offset {
                    low = middle + 1
                } else {
                    high = middle
                }
            }

            return low
        }

        // MARK: 固定网格文本窗口

        private func window(
            around globalOffset: Int
        ) -> NSRange {

            guard let fullText else {
                return NSRange(
                    location: 0,
                    length: 0
                )
            }

            let total = fullText.length

            guard total > 0 else {
                return NSRange(
                    location: 0,
                    length: 0
                )
            }

            let focus = min(
                max(0, globalOffset),
                total
            )

            let capacity =
                MacEPUBTextView.windowLength

            let buffer =
                MacEPUBTextView.leadingBuffer

            // 固定窗口步长使重复访问同一区域
            // 更容易命中富文本缓存。
            let step = max(
                1,
                capacity - buffer * 2
            )

            let base = max(
                0,
                focus - buffer
            )

            var start = (base / step) * step

            if start + capacity > total {
                start = max(
                    0,
                    total - capacity
                )
            }

            var end = min(total, start + capacity)
            // 窗口边缘优先落在完整段落上，避免换窗后重新给半段正文加缩进。
            // 只扫描有限范围，异常超长段落仍保持有界窗口。
            if start > 0 {
                let lower = max(0, start - 4096)
                let newline = fullText.range(of: "\n", options: .backwards,
                    range: NSRange(location: lower, length: start - lower))
                if newline.location != NSNotFound { start = NSMaxRange(newline) }
            }
            if end < total {
                let newline = fullText.range(of: "\n", options: [],
                    range: NSRange(location: end, length: min(4096, total - end)))
                if newline.location != NSNotFound { end = NSMaxRange(newline) }
            }

            let proposed = NSRange(
                location: start,
                length: end - start
            )

            // 避免截断 Unicode 组合字符。
            return fullText
                .rangeOfComposedCharacterSequences(
                    for: proposed
                )
        }

        // MARK: 加载当前窗口

        func reloadWindow(
            around offset: Int,
            viewportY: CGFloat = 10
        ) {
            guard let owner,
                  let textView,
                  let fullText
            else {
                return
            }

            pendingWidthRestore?.cancel()
            pendingWidthRestore = nil
            resizeAnchor = nil
            restoring = true
            generation += 1
            cancelPendingWindowShift()

            pendingSave?.cancel()
            pendingSave = nil

            let target = min(
                max(0, offset),
                fullText.length
            )

            let nextRange = window(
                around: target
            )

            let started = ProcessInfo
                .processInfo
                .systemUptime

            let attributed: NSAttributedString
            let cacheHit: Bool

            if let cached = windowCache.get(
                range: nextRange,
                fontSize: owner.fontSize
            ) {
                attributed = cached
                cacheHit = true

            } else {
                let firstStyle = firstOverlappingStyle(
                    at: nextRange.location
                )

                attributed = owner.makeAttributedWindow(
                    fullText: fullText,
                    range: nextRange,
                    styles: styles,
                    startIndex: firstStyle
                )

                windowCache.put(
                    attributed,
                    range: nextRange,
                    fontSize: owner.fontSize
                )

                cacheHit = false
            }

            windowRange = nextRange

            if let storage = textView.textStorage {
                storage.setAttributedString(
                    attributed
                )
            } else {
                textView.string = attributed.string
            }

            // Temporary layout-manager attributes disappear on text replacement.
            // Reinstall only the currently spoken segment; never mutate source text.
            lastSpeechRange = nil
            lastSpeechLocalRange = nil
            updateSpeechHighlight(owner.speechRange)

            lastGlobalOffset = target

            #if DEBUG
            let elapsed = ProcessInfo
                .processInfo
                .systemUptime - started

            print(
                String(
                    format:
                        "[ReaderMac] 窗口 %d-%d / 缓存%@ / %.3f秒",
                    nextRange.location,
                    NSMaxRange(nextRange),
                    cacheHit ? "命中" : "未命中",
                    elapsed
                )
            )
            #endif

            restorePosition(target, viewportY: viewportY)
        }

        // MARK: 全书 UTF-16 坐标跳转

        func goTo(_ offset: Int, viewportY: CGFloat = 10) {
            invalidateNavigation()
            guard let fullText else {
                return
            }

            let target = min(
                max(0, offset),
                fullText.length
            )

            let start = windowRange.location
            let end = NSMaxRange(windowRange)

            if target < start || target >= end {
                reloadWindow(around: target, viewportY: viewportY)
            } else {
                restorePosition(target, viewportY: viewportY)
            }
        }

        // MARK: - 窗口宽度变化：拖动期间固定首次捕获的锚点

        func handleViewportWidthChange() {
            guard !restoring, !isPageTurning else { return }
            // 滚动条显隐或 TextKit 排版中的瞬时宽度变化，
            // 不得在物理滚动后 0.35 秒触发旧位置恢复。
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastUserScrollAt > 0.35 else { return }
            if resizeAnchor == nil {
                resizeAnchor = snapshotViewport() ?? ViewportAnchor(
                    globalOffset: lastGlobalOffset,
                    yWithinViewport: 10
                )
            }

            pendingSave?.cancel()
            pendingSave = nil
            pendingWidthRestore?.cancel()

            let requestGeneration = generation
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.restoring,
                      self.generation == requestGeneration,
                      let anchor = self.resizeAnchor else { return }
                self.pendingWidthRestore = nil
                // 在用户持续拖拽窗口时不强制全文 layout/scrollRangeToVisible；
                // 下一次检查在窗口结束 live resize 后统一恢复一次锚点。
                if self.scrollView?.window?.inLiveResize == true {
                    self.handleViewportWidthChange()
                    return
                }
                self.resizeAnchor = nil
                self.restorePosition(anchor.globalOffset, viewportY: anchor.yWithinViewport)
            }
            pendingWidthRestore = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
        }

        private func visibleGlobalOffset() -> Int? {
            guard let textView, let fullText, windowRange.length > 0 else { return nil }
            let visible = textView.visibleRect
            guard visible.width > 0, visible.height > 0 else { return nil }
            let local = textView.characterIndexForInsertion(at: NSPoint(
                x: visible.minX + textView.textContainerInset.width + 5,
                y: visible.minY + 10))
            guard local != NSNotFound else { return nil }
            return min(fullText.length, windowRange.location + local)
        }

        // MARK: 恢复阅读位置

        private func restorePosition(
            _ globalOffset: Int,
            viewportY: CGFloat = 10
        ) {
            guard let textView, let scrollView else { return }

            restoring = true
            generation += 1
            pendingSave?.cancel()
            pendingSave = nil

            lastGlobalOffset = globalOffset
            let requestID = generation
            let requestScrollEpoch = scrollEpoch
            let localLength = (textView.string as NSString).length
            let localOffset = min(
                max(0, globalOffset - windowRange.location),
                localLength
            )

            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView,
                      self.generation == requestID,
                      self.scrollEpoch == requestScrollEpoch,
                      self.owner != nil else { return }

                self.layoutWindow()

                // 先让布局系统产生目标行，再使用该字符的准确 Y 值校准。
                textView.scrollRangeToVisible(
                    NSRange(location: localOffset, length: 0)
                )

                // scrollRangeToVisible 只保证“可见”，不能保证出现在原来那一行。
                if let rect = self.localCharacterRect(at: localOffset) {
                    let clip = scrollView.contentView
                    let maximumY = max(
                        0,
                        textView.bounds.height - clip.bounds.height
                    )
                    let desiredY = min(
                        max(0, rect.minY - viewportY),
                        maximumY
                    )
                    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: desiredY))
                    scrollView.reflectScrolledClipView(clip)
                }

                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.generation == requestID,
                          self.scrollEpoch == requestScrollEpoch,
                      self.owner != nil else { return }
                    self.lastGlobalOffset = globalOffset
                    self.restoring = false
                    // 只报告实际显示的位置；目录和链接跳转也走同一进度链路。
                    if let actual = self.visibleGlobalOffset() {
                        self.publishPosition(actual, time: ProcessInfo.processInfo.systemUptime)
                    }
                }
            }
        }

        // MARK: - 实时记录屏幕阅读位置

        func capturePosition() {
            guard !restoring,
                  resizeAnchor == nil,
                  !isPageTurning,
                  let owner,
                  owner.readingMode == .scroll
            else { return }

            // 约 10 Hz 更新右上角进度，同时保持最后一次滚动结果。
            let now = ProcessInfo.processInfo.systemUptime
            let currentGeneration = generation
            pendingSave?.cancel()
            pendingSave = nil

            if now - lastPositionPublishedAt >= 0.10 {
                guard let globalOffset = visibleGlobalOffset() else { return }
                publishPosition(globalOffset, time: now)
            } else {
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.restoring,
                          self.resizeAnchor == nil, !self.isPageTurning,
                          self.owner?.readingMode == .scroll,
                          self.generation == currentGeneration,
                          let liveOffset = self.visibleGlobalOffset()
                    else { return }
                    self.publishPosition(
                        liveOffset,
                        time: ProcessInfo.processInfo.systemUptime
                    )
                }
                pendingSave = work
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.11,
                    execute: work
                )
            }
        }

        private func publishPosition(_ offset: Int, time: TimeInterval) {
            guard !restoring, resizeAnchor == nil else { return }
            lastGlobalOffset = offset
            lastPositionPublishedAt = time
            if offset != lastPositionPublishedOffset {
                lastPositionPublishedOffset = offset
                lastPositionPublishedAt = time
                owner?.onReadingPosition(offset)
            }
            // 不在滚动通知回调中直接更换 NSTextStorage。
            // 否则触控板惯性期间会不断触发「重排 → 恢复 → 重排」循环。
            scheduleWindowShiftCheck()
        }

        // MARK: - 滚动结束后安全切换相邻窗口

        private func scheduleWindowShiftCheck() {
            cancelPendingWindowShift()
            guard owner?.readingMode == .scroll else { return }

            let queuedGeneration = generation
            let queuedScrollEpoch = scrollEpoch
            let work = DispatchWorkItem { [weak self] in
                guard let self,
                      !self.restoring,
                      !self.isPageTurning,
                      self.resizeAnchor == nil,
                      self.generation == queuedGeneration,
                      self.scrollEpoch == queuedScrollEpoch else {
                    return
                }
                // 最后一个物理滚动事件结束至少 0.20 秒。
                let now = ProcessInfo.processInfo.systemUptime
                guard now - self.lastUserScrollAt >= 0.19 else { return }
                self.loadAdjacentWindowIfNeeded()
            }
            pendingWindowShift = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.24,
                execute: work
            )
        }

        private func loadAdjacentWindowIfNeeded() {
            guard let fullText, let scrollView,
                  let textView,
                  let anchor = snapshotViewport() else { return }

            let now = ProcessInfo.processInfo.systemUptime
            // 换窗后短暂冷却，防止 0–40000 / 20000–60000 反复切换。
            guard now - lastWindowShiftAt >= 0.70 else { return }

            let visible = scrollView.contentView.bounds
            guard visible.height > 0 else { return }

            let start = windowRange.location
            let end = NSMaxRange(windowRange)
            let threshold = MacEPUBTextView.edgeThreshold
            let offset = anchor.globalOffset

            // 同时要求「字符偏移接近边界」和「物理视口接近顶/底」。
            // 不能仅凭一次不准确的 UTF-16 采样就更换正文窗口。
            let physicalTop = visible.minY <= visible.height * 1.3
            let remainingBottom = max(0, textView.bounds.height - visible.maxY)
            let physicalBottom = remainingBottom <= visible.height * 1.3

            let needsPrevious = start > 0 &&
                offset < start + threshold && physicalTop
            let needsNext = end < fullText.length &&
                offset > end - threshold && physicalBottom

            guard needsPrevious || needsNext else { return }

            let proposed = window(around: offset)
            guard !NSEqualRanges(proposed, windowRange) else { return }

            lastWindowShiftAt = now
            reloadWindow(
                around: anchor.globalOffset,
                viewportY: anchor.yWithinViewport
            )
        }

        // MARK: - 取消淡入淡出

        func cancelPageAnimation() {
            pageGeneration += 1
            isPageTurning = false

            textView?.layer?.removeAllAnimations()
            textView?.alphaValue = 1
        }

        // MARK: - 翻页入口

        func turnPage(_ direction: Int) {
            guard let owner,
                  owner.readingMode.isPaged,
                  !isPageTurning,
                  !restoring,
                  textView != nil,
                  scrollView != nil
            else {
                return
            }

            let step = direction < 0 ? -1 : 1

            // 普通“翻页”模式已移除，仅剩滚动和淡入淡出。
            beginFadePageTurn(step)
        }

        // MARK: - 淡入淡出

        private func beginFadePageTurn(
            _ direction: Int
        ) {
            guard let textView else {
                return
            }

            isPageTurning = true
            pageGeneration += 1

            let requestID = pageGeneration

            NSAnimationContext.runAnimationGroup({
                context in

                context.duration = 0.11
                context.timingFunction =
                    CAMediaTimingFunction(
                        name: .easeInEaseOut
                    )

                textView.animator().alphaValue = 0.05

            }, completionHandler: { [weak self] in

                guard let self,
                      self.pageGeneration == requestID
                else {
                    return
                }

                self.advancePage(direction)

                NSAnimationContext.runAnimationGroup({
                    context in

                    context.duration = 0.11
                    context.timingFunction =
                        CAMediaTimingFunction(
                            name: .easeInEaseOut
                        )

                    textView.animator().alphaValue = 1

                }, completionHandler: { [weak self] in

                    guard let self,
                          self.pageGeneration == requestID
                    else {
                        return
                    }

                    self.isPageTurning = false
                })
            })
        }

        // MARK: - 整屏换页

        private func advancePage(
            _ direction: Int
        ) {
            guard let scrollView,
                  let textView,
                  let owner
            else {
                return
            }

            let clip = scrollView.contentView
            let visible = clip.bounds

            guard visible.height > 80 else {
                return
            }

            textView.layoutSubtreeIfNeeded()

            // 页面之间保留约一行重叠。
            let overlap = max(
                18,
                owner.fontSize * 1.5
            )

            let distance = max(
                80,
                visible.height - overlap
            )

            let maximumY = max(
                0,
                textView.bounds.height
                    - visible.height
            )

            let proposedY = visible.minY
                + CGFloat(direction) * distance

            let destinationY = min(
                max(0, proposedY),
                maximumY
            )

            // 当前窗口已到达顶部或底部，
            // 再向前/后翻页时切换相邻窗口。
            if abs(destinationY - visible.minY) < 1 {
                moveAcrossWindowBoundary(
                    direction: direction,
                    visible: visible
                )
                return
            }

            clip.scroll(
                to: NSPoint(
                    x: visible.minX,
                    y: destinationY
                )
            )

            scrollView.reflectScrolledClipView(
                clip
            )

            reportVisiblePagePosition()
        }

        // MARK: - 翻页窗口边界

        private func moveAcrossWindowBoundary(
            direction: Int,
            visible: NSRect
        ) {
            guard let textView,
                  let fullText
            else {
                return
            }

            let y: CGFloat

            if direction > 0 {
                y = min(
                    textView.bounds.maxY - 1,
                    visible.maxY - 3
                )
            } else {
                y = max(
                    textView.bounds.minY + 1,
                    visible.minY + 3
                )
            }

            let local = textView
                .characterIndexForInsertion(
                    at: NSPoint(
                        x: visible.minX + 30,
                        y: y
                    )
                )

            guard local != NSNotFound else {
                return
            }

            let currentGlobal =
                windowRange.location + local

            let target: Int

            if direction > 0 {
                target = min(
                    fullText.length,
                    currentGlobal + 1
                )
            } else {
                target = max(
                    0,
                    currentGlobal - 1
                )
            }

            let nextWindow = window(
                around: target
            )

            // 书籍边界或无法再向相邻窗口移动。
            guard !NSEqualRanges(
                nextWindow,
                windowRange
            ) else {
                return
            }

            reloadWindow(around: target)

            owner?.onReadingPosition(target)
        }

        // MARK: - 报告翻页后的位置

        private func reportVisiblePagePosition() {
            guard let textView,
                  let fullText
            else {
                return
            }

            let visible = textView.visibleRect

            let local = textView
                .characterIndexForInsertion(
                    at: NSPoint(
                        x: visible.minX + 30,
                        y: visible.minY + 12
                    )
                )

            guard local != NSNotFound else {
                return
            }

            let global = min(
                max(
                    0,
                    windowRange.location + local
                ),
                fullText.length
            )

            lastGlobalOffset = global

            owner?.onReadingPosition(
                global
            )
        }
    }
}

// MARK: - 支持阅读模式的 NSScrollView

final class MacEPUBModeScrollView: NSScrollView {

    var readingMode: MacEPUBReadingMode = .scroll

    var onPageRequest: ((Int) -> Void)?
    var onUserScroll: (() -> Void)?

    private var accumulatedDelta: CGFloat = 0
    private var lastTurnTime: TimeInterval = 0

    // 正文宽度与当前窗口的可用宽度保持一致。
    // 只在真正变化时更新，避免无意义的 TextKit 重排。
    var onViewportWidthChange: (() -> Void)?

    override func layout() {
        super.layout()

        guard let editor = documentView as? NSTextView else { return }
        let width = max(1, contentView.bounds.width)
        guard abs(editor.frame.width - width) > 0.75 else { return }

        // 必须先保存旧宽度下可见的字符坐标，再让 TextKit 重排。
        onViewportWidthChange?()
        editor.setFrameSize(NSSize(
            width: width,
            height: max(editor.frame.height, contentView.bounds.height)
        ))
        // widthTracksTextView=true：改变 frame 时 NSTextView 自动更新文本容器。
        // 再手动设置 containerSize 会让相同宽度发生两次排版。

    }

    override func scrollWheel(
        with event: NSEvent
    ) {
        // 连续滚动模式完全交给 macOS 处理。
        guard readingMode.isPaged else {
            accumulatedDelta = 0
            onUserScroll?()
            super.scrollWheel(with: event)
            return
        }

        // 忽略触控板手势结束后的惯性事件，
        // 避免一次滑动连续翻多页。
        guard event.momentumPhase.isEmpty else {
            return
        }

        if event.phase == .began {
            accumulatedDelta = 0
        }

        if event.phase == .ended ||
            event.phase == .cancelled {

            accumulatedDelta = 0
            return
        }

        let horizontal = event.scrollingDeltaX
        let vertical = event.scrollingDeltaY

        let delta: CGFloat

        if abs(horizontal) > abs(vertical) {
            delta = horizontal
        } else {
            delta = vertical
        }

        accumulatedDelta += delta

        let threshold: CGFloat =
            event.hasPreciseScrollingDeltas
                ? 28 : 1

        guard abs(accumulatedDelta) >= threshold else {
            return
        }

        let direction = accumulatedDelta < 0
            ? 1 : -1

        accumulatedDelta = 0

        let now = ProcessInfo
            .processInfo
            .systemUptime

        guard now - lastTurnTime >= 0.30 else {
            return
        }

        lastTurnTime = now
        onPageRequest?(direction)
    }
}



// MARK: - 中文正文右键菜单和双击精准朗读

final class MacEPUBInteractionTextView: NSTextView {
    var onStartReadingAtLocalOffset: ((Int, Bool) -> Void)?
    private var contextLocalOffset: Int?

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard event.clickCount == 2 else { return }
        let selected = selectedRange()
        let location: Int
        if selected.location != NSNotFound && selected.location < (string as NSString).length {
            // 原生双击已经选中了词语：直接以词语起点为朗读起点。
            location = selected.location
        } else {
            let point = convert(event.locationInWindow, from: nil)
            location = characterIndexForInsertion(at: point)
        }
        guard location != NSNotFound else { return }
        onStartReadingAtLocalOffset?(location, true)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let offset = characterIndexForInsertion(at: point)
        contextLocalOffset = offset != NSNotFound ? offset : nil

        let result = NSMenu(title: "正文")
        let read = NSMenuItem(title: "从这里开始朗读", action: #selector(readFromContext(_:)), keyEquivalent: "")
        read.target = self
        read.isEnabled = contextLocalOffset != nil
        result.addItem(read)
        result.addItem(.separator())

        let copy = NSMenuItem(title: "复制", action: #selector(copy(_:)), keyEquivalent: "c")
        copy.target = self
        copy.isEnabled = selectedRange().length > 0
        result.addItem(copy)

        let selectAllItem = NSMenuItem(title: "全选", action: #selector(selectAll(_:)), keyEquivalent: "a")
        selectAllItem.target = self
        result.addItem(selectAllItem)
        return result
    }

    @objc private func readFromContext(_ sender: NSMenuItem) {
        guard let offset = contextLocalOffset else { return }
        onStartReadingAtLocalOffset?(offset, false)
    }
}
