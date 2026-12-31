
import SwiftUI
import Combine
import AVFoundation
import MicrosoftCognitiveServicesSpeech
import UniformTypeIdentifiers
import PDFKit
import CoreText
import CryptoKit
import Security

// MARK: - 字号胶囊滑块：进度在圆球中心截止，拖动仅更新局部预览。
struct FontCapsuleSlider: View {
    @Binding var value: Double

    @State private var draggingValue: Double? = nil
    @State private var isDragging = false
    @State private var startedOnThumb = false
    @State private var startRatio = 0.0
    @State private var lastFeedbackStep: Int? = nil

    private let lowerBound = 12.0
    private let upperBound = 32.0
    // 旧版轨道 34pt，新版减半；圆球比轨道略大，数值仍在球心。
    private let railHeight: CGFloat = 22
    private let thumbSize: CGFloat = 32

    private var displayValue: Double {
        min(upperBound, max(lowerBound, draggingValue ?? value))
    }

    private var progress: CGFloat {
        CGFloat((displayValue - lowerBound) / (upperBound - lowerBound))
    }

    var body: some View {
        GeometryReader { geometry in
            let radius = thumbSize / 2
            let travel = max(0, geometry.size.width - thumbSize)
            let centerX = radius + travel * progress

            ZStack(alignment: .leading) {
                // 细轨道居中于 44pt 的交互高度，保证拖动区域足够大。
                Capsule()
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    colors: [Color.accentColor.opacity(0.25),
                                             Color.accentColor.opacity(0.40)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            // 蓝色进度精确延伸至圆球中心，而不是宽度乘百分比。
                            .frame(width: centerX, height: railHeight)
                    }
                    .clipShape(Capsule())
                    .frame(height: railHeight)

                Circle()
                    .fill(Color(uiColor: .systemBackground))
                    .frame(width: thumbSize, height: thumbSize)
                    .overlay {
                        Circle().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.8)
                    }
                    .shadow(color: .black.opacity(isDragging ? 0.17 : 0.12),
                            radius: isDragging ? 4 : 2.5, y: 1.5)
                    .overlay {
                        Text("\(Int(displayValue.rounded()))")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color.primary)
                            .allowsHitTesting(false)
                    }
                    .position(x: centerX, y: 22)
            }
            .frame(width: geometry.size.width, height: 44)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !isDragging {
                            isDragging = true
                            startRatio = (value - lowerBound) / (upperBound - lowerBound)
                            let startCenter = radius + travel * CGFloat(startRatio)
                            startedOnThumb = abs(gesture.startLocation.x - startCenter)
                                <= radius + 8
                            lastFeedbackStep = Int(value.rounded())
                        }

                        let ratio: Double
                        if startedOnThumb {
                            ratio = startRatio + Double(gesture.translation.width / max(1, travel))
                        } else {
                            ratio = Double((gesture.location.x - radius) / max(1, travel))
                        }
                        let clamped = min(1, max(0, ratio))
                        draggingValue = lowerBound + clamped * (upperBound - lowerBound)

                        let step = Int((draggingValue ?? value).rounded())
                        if step != lastFeedbackStep {
                            lastFeedbackStep = step
                            UISelectionFeedbackGenerator().selectionChanged()
                        }
                    }
                    .onEnded { _ in
                        let committed = min(upperBound, max(lowerBound,
                            (draggingValue ?? value).rounded()))
                        // 禁止动画波及整个正文分页；先完成数值同步，再释放拖动状态。
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            value = committed
                            draggingValue = nil
                            isDragging = false
                        }
                        lastFeedbackStep = nil
                    }
            )
        }
        .frame(height: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("字体大小")
        .accessibilityValue("\(Int(displayValue.rounded()))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(upperBound, value + 1)
            case .decrement: value = max(lowerBound, value - 1)
            @unknown default: break
            }
        }
    }
}

// MARK: - 阅读工具的数据结构
enum ReaderTool: String, Identifiable {
    case contents
    case search
    case themeFont

    var id: String { rawValue }
}

struct ReaderChapter: Identifiable {
    let id: Int
    let title: String
    let location: Int
    // 0 = 卷/部，1 = 章节；保留旧调用点的兼容初始化。
    var level: Int = 1
    // 章节所在原文的精确 UTF-16 坐标；同一页上多个标题可正确区分。
    var offset: Int = -1
}

struct ReaderPDFChapterStop {
    let page: Int
    let title: String
}

// 拖动期间只查已构建好的章节索引，不访问 EPUB 文件、不触发分页。
struct ReaderScrubStop {
    let position: Int // EPUB/TXT 为 UTF-16 原文位置，PDF 为原始页索引
    let title: String
}

struct ReaderSearchResult: Identifiable {
    let id: Int
    let location: Int           // 页索引（TXT/EPUB/PDF）
    let utf16Offset: Int?       // TXT/EPUB：原文精确 UTF-16 位置
    let pageMatchOffset: Int    // PDF：页面内精确字符位置
    let matchLength: Int
    let excerpt: String
    let excerptMatchRange: NSRange

    var highlightedExcerpt: Text {
        let raw = excerpt as NSString
        let start = max(0, min(excerptMatchRange.location, raw.length))
        let length = max(0, min(excerptMatchRange.length, raw.length - start))
        let prefix = raw.substring(to: start)
        let hit = raw.substring(with: NSRange(location: start, length: length))
        let suffix = raw.substring(from: start + length)
        return Text(prefix) + Text(hit).bold().foregroundColor(.orange) + Text(suffix)
    }
}

struct ReaderPDFSearchJump: Equatable {
    let id = UUID()
    let pageIndex: Int
    let characterOffset: Int
    let matchLength: Int
}

private struct ReaderTextJump: Equatable {
    let id = UUID()
    let index: Int
}

struct ReaderPDFJump: Equatable {
    let id = UUID()
    let pageIndex: Int
}

// MARK: - 目录与搜索工具（文本处理不占用主线程）
enum ReaderTextTools {
    private static let chapterRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:第[0-9一二三四五六七八九十百千万零〇两]+[章回节卷篇部](?:\s*[^\n]{0,30})?|序章|楔子|前言|后记|尾声|终章|Chapter\s*\d+[^\n]{0,35}|Prologue|Epilogue)\s*$"#,
        options: [.caseInsensitive]
    )

    static func chapters(in chunks: [String]) -> [ReaderChapter] {
        var found: [ReaderChapter] = []
        for (index, chunk) in chunks.enumerated() {
            for line in chunk.components(separatedBy: .newlines) {
                let name = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if name.isEmpty || name.count > 50 { continue }
                let range = NSRange(name.startIndex..<name.endIndex, in: name)
                if chapterRegex.firstMatch(in: name, range: range) != nil {
                    if found.last?.title != name {
                        found.append(ReaderChapter(id: found.count, title: name, location: index))
                    }
                }
                if found.count >= 500 { break }
            }
            if found.count >= 500 { break }
        }
        if found.isEmpty {
            return [ReaderChapter(id: 0, title: "开始阅读", location: 0)]
        }
        if let first = found.first, first.location > 0 {
            found.insert(ReaderChapter(id: -1, title: "开始阅读", location: 0), at: 0)
        }
        return found
    }

    // 搜索结果与渲染页共用 UTF-16 坐标；一页内所有命中都独立列出。
    private static func matches(in text: String, term: String, limit: Int) -> [(NSRange, String, NSRange)] {
        guard !term.isEmpty, limit > 0 else { return [] }
        let original = text as NSString
        var results: [(NSRange, String, NSRange)] = []
        var next = 0
        while next < original.length, results.count < limit {
            let remaining = NSRange(location: next, length: original.length - next)
            let found = original.range(of: term,
                                       options: [.caseInsensitive, .diacriticInsensitive],
                                       range: remaining)
            guard found.location != NSNotFound, found.length > 0 else { break }
            // NSString 截取任意 UTF-16 边界会拆开 emoji / 组合文字，导致搜索摘要出现 �。
            let rough = NSRange(location: max(0, found.location - 30),
                                length: min(original.length, NSMaxRange(found) + 48)
                                    - max(0, found.location - 30))
            let safe = original.rangeOfComposedCharacterSequences(for: rough)
            let snippet = original.substring(with: safe)
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            results.append((found, snippet,
                            NSRange(location: found.location - safe.location, length: found.length)))
            next = NSMaxRange(found)
        }
        return results
    }

    // TXT / EPUB headings are indexed in original UTF-16 offsets. A page can
    // contain multiple chapter starts, so page-number lookup is insufficient.
    static func chapterTitle(atUTF16Offset offset: Int,
                             chapters: [ReaderChapter],
                             pageStarts: [Int]) -> String? {
        var current: String?
        var bestStart = Int.min
        for chapter in chapters {
            let start: Int
            if chapter.offset >= 0 {
                start = chapter.offset
            } else if pageStarts.indices.contains(chapter.location) {
                start = pageStarts[chapter.location]
            } else { continue }
            guard start <= offset, start >= bestStart else { continue }
            if chapter.title != "开始阅读" {
                current = chapter.title
                bestStart = start
            }
        }
        return current
    }

    static func searchText(_ text: String, pageStarts: [Int], term: String) -> [ReaderSearchResult] {
        guard !pageStarts.isEmpty else { return [] }
        let found = matches(in: text, term: term, limit: 250)
        return found.enumerated().map { id, hit in
            let (range, excerpt, highlight) = hit
            // 文档级搜索确保跨页边界的关键词也能命中，分页仅用于确定跳转页。
            var low = 0
            var high = pageStarts.count
            while low < high {
                let middle = (low + high) / 2
                if pageStarts[middle] <= range.location { low = middle + 1 }
                else { high = middle }
            }
            let page = max(0, low - 1)
            return ReaderSearchResult(
                id: id, location: page, utf16Offset: range.location,
                pageMatchOffset: range.location - pageStarts[page],
                matchLength: range.length, excerpt: excerpt, excerptMatchRange: highlight
            )
        }
    }

    static func searchPDF(at url: URL, term: String) throws -> [ReaderSearchResult] {
        guard let document = PDFDocument(url: url) else { throw ReaderError.invalidPDF }
        var results: [ReaderSearchResult] = []
        for page in 0..<document.pageCount {
            guard let content = document.page(at: page)?.string else { continue }
            let matchesOnPage = matches(in: content, term: term, limit: 250 - results.count)
            for (range, excerpt, highlight) in matchesOnPage {
                results.append(ReaderSearchResult(
                    id: results.count, location: page, utf16Offset: nil,
                    pageMatchOffset: range.location, matchLength: range.length,
                    excerpt: excerpt, excerptMatchRange: highlight
                ))
            }
            if results.count >= 250 { break }
        }
        return results
    }
}

// 字号变化会终止已经过时的 CoreText 后台分页，避免多轮竞争 CPU。
final class ReaderPaginationCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }
}

// MARK: - 本地排版缓存（仅缓存页边界，不缓存用户内容或密钥）
// 同一本书、相同字体和画布尺寸再次打开时，不必重新做整本 CoreText 测量。
struct ReaderLayoutCache: Codable {
    let width: Int
    let height: Int
    let fontTenths: Int
    let utf16Length: Int
    let contentDigest: String
    let pageStarts: [Int]
    let pageHeights: [Double]

    static func digest(_ text: String) -> String {
        let hash = SHA256.hash(data: Data(text.utf8))
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    // 缓存按书籍、字号及实际页面尺寸区分。反复调整字号时不再覆盖上一档布局。
    static func url(for id: UUID, size: CGFloat, width: CGFloat, height: CGFloat) -> URL {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let filename = "ReaderLayout_v10_\(id.uuidString)_\(Int((size * 10).rounded()))_\(Int(width.rounded()))_\(Int(height.rounded())).json"
        return directory.appendingPathComponent(filename)
    }

    // 最多保留同一本书最近 6 套字体/画布布局；防止长期使用积累缓存文件。
    static func pruneCaches(for id: UUID, keeping active: URL) {
        let folder = active.deletingLastPathComponent()
        let prefix = "ReaderLayout_v10_\(id.uuidString)_"
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let candidates = urls.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "json" }
        guard candidates.count > 6 else { return }
        let others = candidates.filter { $0 != active }.sorted {
            let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return left > right
        }
        for stale in others.dropFirst(5) { try? FileManager.default.removeItem(at: stale) }
    }

    func valid(size: CGFloat, width: CGFloat, height: CGFloat,
               text: String, digest: String) -> Bool {
        let nsText = text as NSString
        let length = nsText.length
        return self.width == Int(width.rounded()) &&
               self.height == Int(height.rounded()) &&
               fontTenths == Int((size * 10).rounded()) &&
               utf16Length == length && contentDigest == digest &&
               pageStarts.first == 0 &&
               pageStarts.count == pageHeights.count &&
               zip(pageStarts, pageStarts.dropFirst()).allSatisfy { $0 < $1 } &&
               (pageStarts.last ?? 0) < length &&
               pageStarts.allSatisfy { index in
                   index >= 0 && index < length &&
                   nsText.rangeOfComposedCharacterSequence(at: index).location == index
               }
    }
}

// MARK: - 真正的分页引擎（CoreText 精确测量、后台分页）
// 每页只绘制当页的文字；字号或可用高度变化时按原文字符位置重新排版。
struct ReadingPage {
    let attributedText: NSAttributedString
    let plainText: String
    let offset: Int       // 在整本书标准化文本中的 UTF-16 起始位置
    let renderHeight: CGFloat  // 连续滚动时的实际文字高度
}

struct PagedBook {
    let pages: [ReadingPage]
    let chapters: [ReaderChapter]
    let totalLength: Int
}

enum ReaderPaginator {
    // 不擅自替换作品标点。统一换行、清除无意义的空白，保留中英文引号和句读。
    static func normalize(_ source: String) -> String {
        let clean = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\t", with: "    ")

        var lines: [String] = []
        for raw in clean.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            // 原书空行不再与段间距叠加，减少无意义的大面积留白。
            if !line.isEmpty { lines.append(line) }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // 按“卷/部 → 章/回/节”统一识别标题，但标题不再强制独占一页。
    // 仅匹配完整的短行，避免把正文中的“第X章”误识别为标题。
    private static let chapterPattern = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:第[0-9一二三四五六七八九十百千万零〇两]+[卷部章回节篇](?:[ \t·：:—-]*[^\n]{0,32})?|卷[一二三四五六七八九十0-9]+(?:[ \t·：:—-]*[^\n]{0,30})?|序章|楔子|前言|后记|尾声|终章|Chapter[ \t]*\d+[^\n]{0,32}|Part[ \t]*[0-9IVXivx]+[^\n]{0,30}|Prologue|Epilogue)[ \t]*$"#,
        options: [.anchorsMatchLines, .caseInsensitive]
    )

    private static func level(for heading: String) -> Int {
        let title = heading.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.range(of: #"^(?:第[0-9一二三四五六七八九十百千万零〇两]+[卷部]|卷[一二三四五六七八九十0-9]+|Part\s*[0-9IVXivx]+)"#,
                       options: [.regularExpression, .caseInsensitive]) != nil { return 0 }
        return 1
    }

    // CoreText 的版式设置，保证“测量分页”和“页面绘制”使用相同的行距、首行缩进。
    private static func paragraphStyle(size: CGFloat, heading: Bool,
                                       centered: Bool = false,
                                       publisherLayout: Bool = false) -> CTParagraphStyle {
        var alignment: CTTextAlignment = centered ? .center : .natural
        var indent: CGFloat = heading ? 0 : size * 2
        var lineSpacing: CGFloat = size * (publisherLayout ? 0.23 : 0.13)
        var paragraphSpacing: CGFloat = publisherLayout
            ? (heading ? size * 0.66 : size * 0.38)
            : (heading ? size * 0.42 : size * 0.18)
        return withUnsafePointer(to: &alignment) { a in
            withUnsafePointer(to: &indent) { i in
                withUnsafePointer(to: &lineSpacing) { l in
                    withUnsafePointer(to: &paragraphSpacing) { p in
                        let settings: [CTParagraphStyleSetting] = [
                            CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: a),
                            CTParagraphStyleSetting(spec: .firstLineHeadIndent, valueSize: MemoryLayout<CGFloat>.size, value: i),
                            CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: MemoryLayout<CGFloat>.size, value: l),
                            CTParagraphStyleSetting(spec: .paragraphSpacing, valueSize: MemoryLayout<CGFloat>.size, value: p)
                        ]
                        return CTParagraphStyleCreate(settings, settings.count)
                    }
                }
            }
        }
    }

    static func paginate(text: String, size: CGFloat, width: CGFloat, height: CGFloat, dark: Bool,
                         cachedLayout: ReaderLayoutCache? = nil,
                         earlyLocation: Int? = nil,
                         onEarlyPages: (([ReadingPage]) -> Void)? = nil,
                         structuredHeadings: [EPUBParser.Heading] = [],
                         styledRanges: [EPUBParser.StyleRange] = [],
                         sectionBreaks: [Int] = [],
                         publisherLayout: Bool = false,
                         shouldCancel: (() -> Bool)? = nil) -> PagedBook {
        let nsText = text as NSString
        let total = nsText.length
        guard total > 0 else { return PagedBook(pages: [], chapters: [], totalLength: 0) }

        // 对整本书连续分页。旧版在每个章节标题处创建新 framesetter，
        // 导致短章节/卷标题形成“仅一行标题”的浪费页。
        let matches = chapterPattern.matches(in: text, range: NSRange(location: 0, length: total))

        let normalFont = CTFontCreateWithName("PingFangSC-Regular" as CFString, size, nil)
        let chapterFont = CTFontCreateWithName("PingFangSC-Semibold" as CFString,
                                               size * (publisherLayout ? 1.12 : 1.22), nil)
        let normalStyle = paragraphStyle(size: size, heading: false,
                                         publisherLayout: publisherLayout)
        let titleStyle = paragraphStyle(size: size, heading: true,
                                        publisherLayout: publisherLayout)
        let centeredStyle = paragraphStyle(size: size, heading: true,
                                           centered: true, publisherLayout: publisherLayout)

        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let paragraphKey = NSAttributedString.Key(kCTParagraphStyleAttributeName as String)
        let attributes: [NSAttributedString.Key: Any] = [
            fontKey: normalFont,
            colorKey: CGColor(gray: dark ? 1 : 0, alpha: 1),
            paragraphKey: normalStyle
        ]
        let titleAttributes: [NSAttributedString.Key: Any] = [
            fontKey: chapterFont,
            colorKey: CGColor(gray: dark ? 1 : 0, alpha: 1),
            paragraphKey: titleStyle
        ]
        let centeredAttributes: [NSAttributedString.Key: Any] = [
            fontKey: normalFont,
            colorKey: CGColor(gray: dark ? 1 : 0, alpha: 1),
            paragraphKey: centeredStyle
        ]
        let emphasizedAttributes: [NSAttributedString.Key: Any] = [
            fontKey: CTFontCreateWithName("PingFangSC-Medium" as CFString, size, nil),
            colorKey: CGColor(gray: dark ? 1 : 0, alpha: 1),
            paragraphKey: normalStyle
        ]
        // 卷简介属于卷首页面的副标题，避免与“第X卷”同等字号和加粗。
        let introductionAttributes: [NSAttributedString.Key: Any] = [
            fontKey: CTFontCreateWithName("PingFangSC-Medium" as CFString, size * 1.04, nil),
            colorKey: CGColor(gray: dark ? 1 : 0, alpha: 1),
            paragraphKey: titleStyle
        ]
        // 出版方装饰型标题：以独立语义排版，不必完整加载 CSS、背景图片和自带字体。
        // 小型“部名侧签”保持正文坐标不变，但不再作为普通首行缩进段落显示。
        let partTitleAttributes: [NSAttributedString.Key: Any] = [
            fontKey: CTFontCreateWithName("PingFangSC-Semibold" as CFString, size * 1.45, nil),
            colorKey: CGColor(gray: dark ? 1 : 0, alpha: 1),
            paragraphKey: centeredStyle
        ]
        let partNameAttributes: [NSAttributedString.Key: Any] = [
            fontKey: CTFontCreateWithName("PingFangSC-Semibold" as CFString, size * 1.65, nil),
            colorKey: CGColor(gray: dark ? 1 : 0, alpha: 1),
            paragraphKey: centeredStyle
        ]
        let badgeStyle = paragraphStyle(size: size * 0.62, heading: true,
                                        centered: true, publisherLayout: false)
        let chapterBadgeAttributes: [NSAttributedString.Key: Any] = [
            fontKey: CTFontCreateWithName("PingFangSC-Regular" as CFString, size * 0.70, nil),
            colorKey: CGColor(gray: dark ? 0.66 : 0.42, alpha: 1),
            paragraphKey: badgeStyle
        ]
        let chapterNumberAttributes: [NSAttributedString.Key: Any] = [
            fontKey: CTFontCreateWithName("PingFangSC-Semibold" as CFString, size * 1.26, nil),
            colorKey: CGColor(gray: dark ? 1 : 0, alpha: 1),
            paragraphKey: centeredStyle
        ]
        let chapterNameAttributes: [NSAttributedString.Key: Any] = [
            fontKey: CTFontCreateWithName("PingFangSC-Semibold" as CFString, size * 1.43, nil),
            colorKey: CGColor(gray: dark ? 1 : 0, alpha: 1),
            paragraphKey: centeredStyle
        ]

        let path = CGPath(rect: CGRect(x: 0, y: 0,
            width: max(140, width), height: max(150, height - 8)), transform: nil)
        var pages: [ReadingPage] = []
        var toc: [ReaderChapter] = []

        let attributed = NSMutableAttributedString(string: text, attributes: attributes)
        // TXT 无出版方样式才按标题正则加粗。EPUB 优先遵循原始 XHTML：
        // 同一个"第X章"若是目录链接，就只显示蓝色普通文字，不变成黑色粗体。
        if styledRanges.isEmpty {
            for heading in matches { attributed.addAttributes(titleAttributes, range: heading.range) }
            for heading in structuredHeadings where heading.offset >= 0 &&
                heading.offset + (heading.title as NSString).length <= total {
                let candidate = nsText.substring(with: NSRange(location: heading.offset,
                    length: (heading.title as NSString).length))
                if candidate == heading.title {
                    attributed.addAttributes(titleAttributes,
                        range: NSRange(location: heading.offset, length: (heading.title as NSString).length))
                }
            }
        } else {
            // 出版方语义区间来自解析后的正文 UTF-16 坐标，长度不允许越界。
            // 合并在一个 attributedText 内以保持朗读、目录、分页全局索引一致。
            for run in styledRanges where run.offset >= 0 && run.length > 0 &&
                run.offset <= total - run.length {
                let style: [NSAttributedString.Key: Any]
                switch run.kind {
                case "chapter": style = titleAttributes
                case "introduction": style = introductionAttributes
                case "partTitle": style = partTitleAttributes
                case "partName": style = partNameAttributes
                case "chapterBadge": style = chapterBadgeAttributes
                case "chapterNumber": style = chapterNumberAttributes
                case "chapterName": style = chapterNameAttributes
                case "link": style = attributes
                case "centered": style = centeredAttributes
                case "emphasized": style = emphasizedAttributes
                default: continue
                }
                let range = NSRange(location: run.offset, length: run.length)
                attributed.addAttributes(style, range: range)

            }
        }
        var framesetter: CTFramesetter?
        var start = 0
        var earlyPublished = false
        let cacheStarts = cachedLayout?.pageStarts ?? []
        let cacheHeights = cachedLayout?.pageHeights ?? []
        if cacheStarts.count == cacheHeights.count && !cacheStarts.isEmpty {
            // 复用真实的排版分页边界和高度；逐页生成富文本即可。
            for index in cacheStarts.indices {
                if shouldCancel?() == true { return PagedBook(pages: [], chapters: [], totalLength: total) }
                let from = cacheStarts[index]
                let to = index + 1 < cacheStarts.count ? cacheStarts[index + 1] : total
                guard from >= 0, to > from, to <= total else { break }
                let sub = attributed.attributedSubstring(from: NSRange(location: from, length: to - from))
                pages.append(ReadingPage(attributedText: sub, plainText: sub.string,
                    offset: from, renderHeight: CGFloat(cacheHeights[index])))
                // 热打开：已命中页边界缓存，先把记忆位置附近的页面交给 UI，
                // 不等待整个章节列表与数千页富文本全部拼装完毕。
                if !earlyPublished, let earlyLocation, let onEarlyPages,
                   to > earlyLocation, pages.count >= 2 {
                    earlyPublished = true
                    onEarlyPages(pages)
                }
            }
            if pages.count == cacheStarts.count { start = total }
            else { pages = [] }
        }
        // 一本书内的不同 XHTML 文件有可能对应出版方明确的新章起页。
        // 只在此处断页，而不是对章节目录中每一个标题强制断页。
        let hardBreaks = Array(Set(sectionBreaks.filter { $0 > 0 && $0 < total })).sorted()
        let realTitleOffsets = Set(styledRanges.filter {
            ["chapter", "partTitle", "chapterNumber"].contains($0.kind)
        }.map(\.offset))
        var breakCursor = 0
        // 章节匹配按正文坐标排序；逐页移动指针，避免长篇小说每页都遍历整本章节。
        var headingCursor = 0
        while start < attributed.length {
            if shouldCancel?() == true { return PagedBook(pages: [], chapters: [], totalLength: total) }
            while breakCursor < hardBreaks.count && hardBreaks[breakCursor] <= start {
                breakCursor += 1
            }
            if framesetter == nil {
                framesetter = CTFramesetterCreateWithAttributedString(attributed)
            }
            let frame = CTFramesetterCreateFrame(framesetter!, CFRangeMake(start, 0), path, nil)
            let visible = CTFrameGetVisibleStringRange(frame)
            var amount = max(1, min(attributed.length - start,
                                    visible.length > 0 ? visible.length : 1))
            if breakCursor < hardBreaks.count {
                amount = min(amount, hardBreaks[breakCursor] - start)
            }
            // 孤行保护：如果一页尾部只容得下标题而容不下正文，
            // 把标题移到下一页；不会再产生只有标题的一页。
            while headingCursor < matches.count &&
                    matches[headingCursor].range.location < start {
                headingCursor += 1
            }
            var nextHeading = headingCursor
            while nextHeading < matches.count {
                let heading = matches[nextHeading]
                guard heading.range.location < start + amount else { break }
                if styledRanges.isEmpty || realTitleOffsets.contains(heading.range.location) {
                    let endOfHeading = NSMaxRange(heading.range)
                    let trailing = start + amount - endOfHeading
                    if heading.range.location > start && trailing >= 0 && trailing < 18 {
                        amount = heading.range.location - start
                    }
                    break
                }
                nextHeading += 1
            }
            // CoreText / EPUB 强制分段边界可能落在 Unicode 组合字符内部。
            // 调整为完整字符序列，绝不把 emoji / 代理项拆成两个页面。
            let rawEnd = start + amount
            if rawEnd < total {
                let sequence = nsText.rangeOfComposedCharacterSequence(at: rawEnd)
                if sequence.location < rawEnd {
                    amount = (sequence.location > start
                        ? sequence.location : NSMaxRange(sequence)) - start
                }
            }
            let range = NSRange(location: start, length: amount)
            let sub = attributed.attributedSubstring(from: range)
            // 横向分页已经由 CTFrame 的 visible range 精确计算。
            // 连续滚动另由 TextKit 2 排版，不再为每一页重复创建 framesetter
            // 并测量 scroll-only 的高度（超长图书的字号重排热点）。
            pages.append(ReadingPage(
                attributedText: sub,
                plainText: sub.string,
                offset: start,
                renderHeight: height
            ))
            start += amount
            // 冷启动：恢复页码所需的前几页准备好后就先交给 UI。
            // 剩余整本分页继续在后台，不强迫用户盯着加载画面。
            if !earlyPublished, let earlyLocation, let onEarlyPages,
               start > earlyLocation && pages.count >= 2 {
                earlyPublished = true
                onEarlyPages(pages)
            }
        }
        // EPUB 优先采用出版方 OPF/nav + XHTML 标题的绝对字符位置。
        // 相同的标题可能位于同一页，目录勾选必须基于 offset，而不是 pageIndex。
        let selections: [EPUBParser.Heading] = structuredHeadings.isEmpty
            ? matches.map { heading in
                let title = nsText.substring(with: heading.range)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return EPUBParser.Heading(title: title, offset: heading.range.location,
                                          level: level(for: title))
              }
            : structuredHeadings
        var seenOffsets = Set<Int>()
        for heading in selections.sorted(by: { $0.offset < $1.offset }) {
            guard heading.offset >= 0, heading.offset < total,
                  seenOffsets.insert(heading.offset).inserted else { continue }
            var low = 0
            var high = pages.count
            while low < high {
                let middle = (low + high) / 2
                if pages[middle].offset <= heading.offset { low = middle + 1 }
                else { high = middle }
            }
            toc.append(ReaderChapter(id: toc.count, title: heading.title,
                                     location: max(0, low - 1),
                                     level: heading.level, offset: heading.offset))
        }

        if toc.isEmpty {
            toc = [ReaderChapter(id: 0, title: "开始阅读", location: 0)]
        } else if toc.first?.location != 0 {
            toc.insert(ReaderChapter(id: -1, title: "开始阅读", location: 0), at: 0)
        }
        return PagedBook(pages: pages, chapters: toc, totalLength: total)
    }
}

// 滑动、淡入淡出与连续滚动共用同一套朗读/搜索文字颜色。
enum ReaderHighlightPalette {
    static func spoken(isDark: Bool) -> UIColor {
        isDark ? UIColor(red: 1.0, green: 0.74, blue: 0.22, alpha: 1)
               : UIColor(red: 0.06, green: 0.39, blue: 0.85, alpha: 1)
    }
    static let search = UIColor.systemOrange
}

// 页面显示使用 CoreText，与分页计算完全相同，减少断字和页末溢出。
final class ReaderPageCanvas: UIView {
    private var cachedFrame: CTFrame?
    private var cachedFrameSize = CGSize.zero
    private func invalidateFrame() {
        cachedFrame = nil
        setNeedsDisplay()
    }
    var page = NSAttributedString(string: "") {
        didSet { invalidateFrame() }
    }
    var pageOffset = 0 { didSet { if pageOffset != oldValue { invalidateFrame() } } }
    var highlightedParagraph: NSRange? {
        didSet { if highlightedParagraph != oldValue { invalidateFrame() } }
    }
    var darkHighlight = false { didSet { if darkHighlight != oldValue { invalidateFrame() } } }
    var searchMatchRange: NSRange? {
        didSet { if searchMatchRange != oldValue { invalidateFrame() } }
    }

    // 搜索匹配优先于朗读段落颜色；二者都只改变颜色，不影响 CoreText 排版。
    private var displayedPage: NSAttributedString {
        guard page.length > 0 else { return page }
        let result = NSMutableAttributedString(attributedString: page)
        func apply(_ global: NSRange?, color: CGColor, underline: Bool = false) {
            guard let global else { return }
            let lower = max(pageOffset, global.location)
            let upper = min(pageOffset + page.length, NSMaxRange(global))
            guard lower < upper else { return }
            let visible = NSRange(location: lower - pageOffset, length: upper - lower)
            result.addAttribute(NSAttributedString.Key(kCTForegroundColorAttributeName as String),
                                value: color, range: visible)
            if underline {
                result.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue,
                                    range: visible)
                result.addAttribute(.underlineColor, value: UIColor.systemOrange,
                                    range: visible)
            }
        }
        apply(highlightedParagraph, color: ReaderHighlightPalette.spoken(isDark: darkHighlight).cgColor)
        apply(searchMatchRange, color: ReaderHighlightPalette.search.cgColor, underline: true)
        return result
    }
    var onSingleTap: (() -> Void)?
    var onLinkTap: ((Int) -> Void)?
    var onDoubleTap: ((Int) -> Void)?
    var onSwipe: ((Int) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw

        let single = UITapGestureRecognizer(target: self, action: #selector(singleTapped(_:)))
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        addGestureRecognizer(single)
        addGestureRecognizer(double)

        let left = UISwipeGestureRecognizer(target: self, action: #selector(swipedLeft))
        left.direction = .left
        addGestureRecognizer(left)
        let right = UISwipeGestureRecognizer(target: self, action: #selector(swipedRight))
        right.direction = .right
        addGestureRecognizer(right)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    override func layoutSubviews() {
        super.layoutSubviews()
        if cachedFrameSize != bounds.size { invalidateFrame() }
    }

    private func textFrame() -> CTFrame {
        if cachedFrameSize == bounds.size, let cachedFrame { return cachedFrame }
        let insetHeight = max(1, bounds.height - 8)
        let path = CGPath(rect: CGRect(x: 0, y: 0,
            width: max(1, bounds.width), height: insetHeight), transform: nil)
        let framesetter = CTFramesetterCreateWithAttributedString(displayedPage)
        let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, 0), path, nil)
        cachedFrameSize = bounds.size
        cachedFrame = frame
        return frame
    }

    override func draw(_ rect: CGRect) {
        guard page.length > 0, let context = UIGraphicsGetCurrentContext() else { return }
        context.saveGState()
        context.textMatrix = .identity
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        CTFrameDraw(textFrame(), context)
        context.restoreGState()
    }

    // EPUB 内的蓝色目录是可点按的真正链接，不只是装饰性蓝字。
    private func linkedOffset(at point: CGPoint) -> Int? {
        guard page.length > 0 else { return nil }
        let frame = textFrame()
        let lines = CTFrameGetLines(frame) as! [CTLine]
        guard !lines.isEmpty else { return nil }
        var origins = Array(repeating: CGPoint.zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), &origins)
        let position = CGPoint(x: point.x, y: bounds.height - point.y)
        for (i, line) in lines.enumerated() {
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let lineWidth = CGFloat(CTLineGetTypographicBounds(line,
                &ascent, &descent, &leading))
            guard position.y >= origins[i].y - descent - 5,
                  position.y <= origins[i].y + ascent + 5,
                  position.x >= origins[i].x,
                  position.x <= origins[i].x + lineWidth else { continue }
            let local = CGPoint(x: position.x - origins[i].x, y: 0)
            let index = CTLineGetStringIndexForPosition(line, local)
            guard index >= 0 && index < page.length,
                  let number = page.attribute(NSAttributedString.Key("ReaderLinkTarget"),
                         at: index, effectiveRange: nil) as? NSNumber else { continue }
            return number.intValue
        }
        return nil
    }

    @objc private func singleTapped(_ gesture: UITapGestureRecognizer) {
        if let destination = linkedOffset(at: gesture.location(in: self)),
           let onLinkTap {
            onLinkTap(destination)
        } else { onSingleTap?() }
    }
    @objc private func swipedLeft() { onSwipe?(1) }
    @objc private func swipedRight() { onSwipe?(-1) }

    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        guard page.length > 0 else { return }
        let frame = textFrame()
        let lines = CTFrameGetLines(frame) as! [CTLine]
        guard !lines.isEmpty else { return }
        var origins = Array(repeating: CGPoint.zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), &origins)

        let point = gesture.location(in: self)
        let y = bounds.height - point.y
        let nearest = origins.indices.min {
            abs(origins[$0].y - y) < abs(origins[$1].y - y)
        } ?? 0
        let line = lines[nearest]
        let local = CGPoint(x: point.x - origins[nearest].x, y: 0)
        let index = CTLineGetStringIndexForPosition(line, local)
        guard index != kCFNotFound else { return }
        onDoubleTap?(min(max(0, index), page.length - 1))
    }
}

struct ReaderPageView: UIViewRepresentable {
    let page: NSAttributedString
    var pageOffset = 0
    var highlightedParagraph: NSRange? = nil
    var darkHighlight = false
    var searchMatchRange: NSRange? = nil
    let onSingleTap: () -> Void
    let onDoubleTap: (Int) -> Void
    let onSwipe: (Int) -> Void
    var onLinkTap: ((Int) -> Void)? = nil
    var swipeEnabled = true

    func makeUIView(context: Context) -> ReaderPageCanvas { ReaderPageCanvas() }
    func updateUIView(_ view: ReaderPageCanvas, context: Context) {
        if view.page !== page { view.page = page }
        view.pageOffset = pageOffset
        view.highlightedParagraph = highlightedParagraph
        view.darkHighlight = darkHighlight
        view.searchMatchRange = searchMatchRange
        view.onSingleTap = onSingleTap
        view.onLinkTap = onLinkTap
        view.onDoubleTap = onDoubleTap
        view.onSwipe = onSwipe
        for gesture in view.gestureRecognizers ?? [] where gesture is UISwipeGestureRecognizer {
            gesture.isEnabled = swipeEnabled
        }
    }
}

// MARK: - 翻页效果（阅读位置始终以原文 UTF-16 偏移保存）
enum ReaderPageEffect: String {
    case slide, fade, scroll
}

struct ReaderScrollJump: Equatable {
    let id = UUID()
    let pageIndex: Int
    let utf16Offset: Int?
    let viewportDirection: Int?
    init(pageIndex: Int, utf16Offset: Int? = nil, viewportDirection: Int? = nil) {
        self.viewportDirection = viewportDirection
        self.pageIndex = pageIndex
        self.utf16Offset = utf16Offset
    }
}

// 通过 UIKit 的 UIPageViewController 提供真正可跟手的水平翻页。
struct ReaderSlidingPager: UIViewControllerRepresentable {
    let pages: [ReadingPage]
    @Binding var selection: Int
    let generation: UUID
    let highlightedParagraph: NSRange?
    let darkHighlight: Bool
    let searchMatchRange: NSRange?
    let onSingleTap: () -> Void
    let onDoubleTap: (Int) -> Void
    var onLinkTap: ((Int) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        pager.view.backgroundColor = .clear
        let coordinator = context.coordinator
        coordinator.generation = generation
        pager.dataSource = coordinator
        pager.delegate = coordinator
        if let initial = coordinator.pageController(at: selection) {
            pager.setViewControllers([initial], direction: .forward, animated: false)
        }
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        for case let controller as PageController in pager.viewControllers ?? [] {
            controller.canvas.highlightedParagraph = highlightedParagraph
            controller.canvas.darkHighlight = darkHighlight
            controller.canvas.searchMatchRange = searchMatchRange
        }
        if coordinator.generation != generation {
            coordinator.generation = generation
            coordinator.isTurningInteractively = false
            if let page = coordinator.pageController(at: selection) {
                pager.setViewControllers([page], direction: .forward, animated: false)
            }
            return
        }
        // SwiftUI 的进度/朗读通知可能在原生跟手滑动途中触发 update。
        // 等交互结束再接收最终选择，禁止将未提交的 selection 强行设回旧页。
        guard !coordinator.isTurningInteractively else { return }
        guard let current = pager.viewControllers?.first as? PageController,
              current.index != selection,
              let target = coordinator.pageController(at: selection) else { return }
        pager.setViewControllers([target],
                                 direction: selection > current.index ? .forward : .reverse,
                                 animated: false)
    }

    static func dismantleUIViewController(_ pager: UIPageViewController, coordinator: Coordinator) {
        coordinator.active = false
        pager.delegate = nil
        pager.dataSource = nil
    }

    final class PageController: UIViewController {
        let index: Int
        let canvas: ReaderPageCanvas
        init(index: Int, attributedText: NSAttributedString,
             pageOffset: Int, highlightedParagraph: NSRange?, darkHighlight: Bool,
             searchMatchRange: NSRange?) {
            self.index = index
            self.canvas = ReaderPageCanvas(frame: .zero)
            super.init(nibName: nil, bundle: nil)
            canvas.page = attributedText
            canvas.pageOffset = pageOffset
            canvas.highlightedParagraph = highlightedParagraph
            canvas.darkHighlight = darkHighlight
            canvas.searchMatchRange = searchMatchRange
            // UIKit 分页控制器负责横向拖动，避免与画布的轻扫手势竞争。
            for gesture in canvas.gestureRecognizers ?? [] where gesture is UISwipeGestureRecognizer {
                gesture.isEnabled = false
            }
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }
        override func loadView() { view = canvas }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: ReaderSlidingPager
        var generation: UUID?
        var active = true
        var isTurningInteractively = false
        init(_ parent: ReaderSlidingPager) { self.parent = parent }

        func pageController(at index: Int) -> PageController? {
            guard active, parent.pages.indices.contains(index) else { return nil }
            let controller = PageController(
                index: index, attributedText: parent.pages[index].attributedText,
                pageOffset: parent.pages[index].offset,
                highlightedParagraph: parent.highlightedParagraph,
                darkHighlight: parent.darkHighlight,
                searchMatchRange: parent.searchMatchRange)
            controller.canvas.onSingleTap = { [weak self] in
                guard let self, self.active else { return }
                self.parent.onSingleTap()
            }
            controller.canvas.onLinkTap = { [weak self] target in
                guard let self, self.active else { return }
                self.parent.onLinkTap?(target)
            }
            controller.canvas.onDoubleTap = { [weak self] localOffset in
                guard let self, self.active, self.parent.pages.indices.contains(index) else { return }
                self.parent.onDoubleTap(self.parent.pages[index].offset + localOffset)
            }
            return controller
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let page = viewController as? PageController else { return nil }
            return pageController(at: page.index - 1)
        }
        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let page = viewController as? PageController else { return nil }
            return pageController(at: page.index + 1)
        }
        func pageViewController(_ pageViewController: UIPageViewController,
                                willTransitionTo pendingViewControllers: [UIViewController]) {
            guard active else { return }
            isTurningInteractively = true
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController],
                                transitionCompleted completed: Bool) {
            guard active else { return }
            isTurningInteractively = false
            guard completed,
                  let current = pageViewController.viewControllers?.first as? PageController else { return }
            parent.selection = current.index
        }
    }
}

// 连续滚动专用引擎已拆分至 ReaderContinuousTextView.swift。

// MARK: - PDF 横向单页翻页，不使用纵向连续滚动
struct PDFReaderView: UIViewRepresentable {
    let document: PDFDocument
    @Binding var currentPageIndex: Int
    let jump: ReaderPDFJump?
    let searchJump: ReaderPDFSearchJump?
    let onTap: () -> Void
    let effect: ReaderPageEffect

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        let coordinator = context.coordinator
        coordinator.ownedView = view
        coordinator.active = true
        coordinator.lastJumpID = jump?.id
        view.displayMode = effect == .scroll ? .singlePageContinuous : .singlePage
        view.displayDirection = effect == .scroll ? .vertical : .horizontal
        view.usePageViewController(effect == .slide, withViewOptions: nil)
        view.autoScales = true
        view.backgroundColor = .systemBackground

        // PDFKit 赋值 document / 变更分页模式时会短暂发出「第 0 页」事件。
        // 启动保护期内不允许这些内部事件覆盖阅读进度。
        let wanted = max(0, min(currentPageIndex, max(0, document.pageCount - 1)))
        coordinator.restore(page: wanted, document: document, on: view)
        if effect == .fade {
            let left = UISwipeGestureRecognizer(target: coordinator,
                                                 action: #selector(Coordinator.fadeSwipe(_:)))
            left.direction = .left
            view.addGestureRecognizer(left)
            let right = UISwipeGestureRecognizer(target: coordinator,
                                                  action: #selector(Coordinator.fadeSwipe(_:)))
            right.direction = .right
            view.addGestureRecognizer(right)
        }
        let tap = UITapGestureRecognizer(target: coordinator,
                                         action: #selector(Coordinator.tapped(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        NotificationCenter.default.addObserver(
            coordinator,
            selector: #selector(Coordinator.pageChanged(_:)),
            name: .PDFViewPageChanged,
            object: view
        )
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if view.document !== document {
            coordinator.restore(page: currentPageIndex, document: document, on: view)
        }
        if let jump, coordinator.lastJumpID != jump.id {
            coordinator.lastJumpID = jump.id
            coordinator.restore(page: jump.pageIndex, document: document, on: view)
        }
        if let searchJump, coordinator.lastSearchJumpID != searchJump.id {
            coordinator.lastSearchJumpID = searchJump.id
            coordinator.focus(searchJump, document: document, on: view)
        }
    }

    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
        coordinator.active = false
        coordinator.ownedView = nil
        NotificationCenter.default.removeObserver(coordinator)
    }

    final class Coordinator: NSObject {
        var parent: PDFReaderView
        weak var ownedView: PDFView?
        var active = true
        var lastJumpID: UUID?
        var lastSearchJumpID: UUID?
        private var suppressUntil: TimeInterval = 0
        private var restoreVersion = UUID()
        init(_ parent: PDFReaderView) { self.parent = parent }

        func restore(page requested: Int, document: PDFDocument, on view: PDFView) {
            let target = max(0, min(requested, max(0, document.pageCount - 1)))
            let version = UUID()
            restoreVersion = version
            suppressUntil = ProcessInfo.processInfo.systemUptime + 0.40
            if view.document !== document {
                view.document = document
                view.autoScales = true
            }
            if let pdfPage = document.page(at: target) { view.go(to: pdfPage) }
            // SDK 在初始化 UIPageViewController 后可能再把可见页设回首页，
            // 下一轮布局再次确认目标页，但不覆盖用户已保存的页码。
            for delay in [0.12, 0.28] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak view] in
                    guard let self, self.active, self.restoreVersion == version,
                          let view, self.ownedView === view else { return }
                    if let pdfPage = document.page(at: target),
                       view.currentPage !== pdfPage { view.go(to: pdfPage) }
                }
            }
        }

        // PDF 搜索结果对应原始页内精确字符范围，不仅跳到页首。
        func focus(_ jump: ReaderPDFSearchJump, document: PDFDocument, on view: PDFView) {
            guard let page = document.page(at: jump.pageIndex) else { return }
            if view.currentPage !== page { view.go(to: page) }
            let requestID = jump.id
            // 等 PDFKit 的内部页面恢复动画结束后再跳到匹配文字矩形。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) { [weak self, weak view] in
                guard let self, self.active, self.lastSearchJumpID == requestID,
                      let view, self.ownedView === view else { return }
                let last = max(0, jump.characterOffset + jump.matchLength - 1)
                guard let selection = document.selection(
                    from: page, atCharacterIndex: jump.characterOffset,
                    to: page, atCharacterIndex: last
                ) else { return }
                view.setCurrentSelection(selection, animate: true)
                view.go(to: selection)
            }
        }

        @objc func tapped(_ sender: UITapGestureRecognizer) {
            if sender.state == .ended { parent.onTap() }
        }

        @objc func fadeSwipe(_ gesture: UISwipeGestureRecognizer) {
            guard let view = gesture.view as? PDFView,
                  let document = view.document,
                  let current = view.currentPage else { return }
            let delta = gesture.direction == .left ? 1 : -1
            let index = document.index(for: current) + delta
            guard let next = document.page(at: index) else { return }
            UIView.transition(with: view, duration: 0.23,
                              options: [.transitionCrossDissolve, .allowUserInteraction],
                              animations: { view.go(to: next) }, completion: nil)
        }

        @objc func pageChanged(_ notification: Notification) {
            guard active, let view = notification.object as? PDFView,
                  ownedView === view, let doc = view.document,
                  let page = view.currentPage else { return }
            let index = doc.index(for: page)
            guard index >= 0 else { return }
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, self.active, let view,
                      self.ownedView === view,
                      ProcessInfo.processInfo.systemUptime >= self.suppressUntil,
                      let doc = view.document, let actual = view.currentPage,
                      doc.index(for: actual) == index else { return }
                if self.parent.currentPageIndex != index {
                    self.parent.currentPageIndex = index
                }
            }
        }
    }
}

// 遵循系统「减弱动态效果」，轻触卡片时提供微小的压感反馈。
struct ReaderToolPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.76 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: configuration.isPressed)
    }
}

// 圆角卡片与 iOS 系统动态材质配合；六个操作拥有独立的可点击边界。
extension View {
    func readerToolTile() -> some View {
        self
            .background(Color(uiColor: ReaderMenuPalette.card),
                        in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(Color(uiColor: ReaderMenuPalette.border), lineWidth: 0.8))
            .shadow(color: Color(uiColor: ReaderMenuPalette.shadow), radius: 7, y: 3)
    }
}

// 拖动目录时专用的只读 PDF 页预览。与真正的 PDFReaderView 完全隔离，
// 不绑定 pdfPageIndex，也不发出页码/记忆通知。
struct ReaderPDFScrubPreview: UIViewRepresentable {
    let document: PDFDocument
    let page: Int

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.displayMode = .singlePage
        view.displayDirection = .horizontal
        view.displaysPageBreaks = false
        view.autoScales = true
        view.isUserInteractionEnabled = false
        view.backgroundColor = .systemBackground
        view.document = document
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
        guard document.pageCount > 0 else { return }
        let target = min(max(0, page), document.pageCount - 1)
        if let pdfPage = document.page(at: target), view.currentPage !== pdfPage {
            view.go(to: pdfPage)
        }
    }
}
