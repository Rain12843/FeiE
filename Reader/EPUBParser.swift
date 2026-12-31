import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import ZIPFoundation

// EPUB 2/3：严格按 OPF spine 保留出版方正文与目录链接，另外解析 NCX/nav 用于阅读器侧目录。
// 为 CoreText 保存正文的标题、链接、对齐方式、页面分隔和 UTF-16 坐标；不执行任意 HTML/CSS。
enum EPUBParser {
    struct Heading: Codable {
        let title: String
        let offset: Int     // 规范化后的正文 UTF-16 偏移（不是页码）
        let level: Int      // 0 卷/部，1 章/节
    }
    // 这些区间指向最终正文的 UTF-16 坐标，与目录、书签、语音高亮共用坐标系。
    // 相比把 XHTML 全部降为纯文本，这能保留出版方的标题、目录链接和段落层次。
    struct StyleRange: Codable {
        let offset: Int
        let length: Int
        let kind: String  // chapter / introduction / link / centered / emphasized
        let destination: Int?  // 点击目录超链接时的正文 UTF-16 目标
        init(offset: Int, length: Int, kind: String, destination: Int? = nil) {
            self.offset = offset
            self.length = length
            self.kind = kind
            self.destination = destination
        }
    }
    struct SpineRange: Codable, Equatable {
        let href: String          // ZIP 根目录相对路径，OPF spine 的稳定资源标识
        let startUTF16: Int       // 压平文本中本 XHTML 的起始位置
        let lengthUTF16: Int
    }
    struct Document: Codable {
        let text: String
        let headings: [Heading]
        let styles: [StyleRange]
        let pageBreaks: [Int]
        let spineRanges: [SpineRange]

        init(text: String, headings: [Heading], styles: [StyleRange],
             pageBreaks: [Int], spineRanges: [SpineRange] = []) {
            self.text = text
            self.headings = headings
            self.styles = styles
            self.pageBreaks = pageBreaks
            self.spineRanges = spineRanges
        }
        private enum CodingKeys: String, CodingKey {
            case text, headings, styles, pageBreaks, spineRanges
        }
        init(from decoder: Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            text = try box.decode(String.self, forKey: .text)
            headings = try box.decode([Heading].self, forKey: .headings)
            styles = try box.decode([StyleRange].self, forKey: .styles)
            pageBreaks = try box.decode([Int].self, forKey: .pageBreaks)
            // 老缓存可读，缺少范围时采用保守的全文匹配回退。
            spineRanges = try box.decodeIfPresent([SpineRange].self, forKey: .spineRanges) ?? []
        }
    }
    enum ParseError: LocalizedError {
        case unreadableArchive, missingPackage, missingText
        var errorDescription: String? {
            switch self {
            case .unreadableArchive: return "EPUB 压缩包无法读取"
            case .missingPackage: return "EPUB 缺少有效 OPF 正文顺序"
            case .missingText: return "EPUB 未找到可阅读的正文"
            }
        }
    }
    // 保留旧版 API，项目中其它调用 EPUBParser.read(from:) 不必更改。
    static func read(from url: URL) throws -> String { try readDocument(from: url).text }

    static func readDocument(from url: URL) throws -> Document {
        let archive: Archive
        do {
            archive = try Archive(url: url, accessMode: .read, pathEncoding: nil)
        } catch {
            throw ParseError.unreadableArchive
        }
        let budget = EPUBResourceBudget()
        try budget.preflight(archive)
        var allPaths: [String: String] = [:]
        for item in archive where item.type == .file { allPaths[item.path.lowercased()] = item.path }
        func actual(_ candidate: String) -> String? { allPaths[candidate.lowercased()] }
        func data(_ path: String) throws -> Data? {
            guard let real = actual(path), let entry = archive[real] else { return nil }
            return try budget.extract(entry, from: archive)
        }
        func string(_ path: String) throws -> String? {
            guard let bytes = try data(path) else { return nil }
            // 与正文导入共用 BOM、UTF-16 字节序和简繁中文旧编码检测。
            // 无 BOM 的 UTF-16 不可盲猜，否则 GBK 或 UTF-16 LE 会变成乱码。
            return (try? TextEncodingDetector.decode(bytes).text)
                ?? String(data: bytes, encoding: .isoLatin1)
        }

        let container = try string("META-INF/container.xml") ?? ""
        let root = EPUBPackageXML()
        if !container.isEmpty { root.parse(container) }
        var opfPath = root.rootFile
        if opfPath.isEmpty {
            opfPath = archive.map(\.path).first { $0.lowercased().hasSuffix(".opf") } ?? ""
        }
        guard let safeOPF = EPUBResourceBudget.resourcePath(opfPath),
              let actualOPF = allPaths[safeOPF.lowercased()] else { throw ParseError.missingPackage }
        opfPath = actualOPF
        guard let opf = try string(opfPath) else { throw ParseError.missingPackage }
        let package = EPUBPackageXML()
        package.parse(opf)
        let rootFolder = (opfPath as NSString).deletingLastPathComponent
        func resolve(_ href: String, relativeTo parent: String) -> String {
            EPUBResourceBudget.resourcePath(href, relativeTo: parent) ?? ""
        }
        let paths: [(String, String)] = try package.spine.compactMap { id in
            guard let item = package.items[id],
                  item.mediaType.contains("xhtml") || item.mediaType.contains("html") ||
                  item.href.lowercased().hasSuffix(".xhtml") || item.href.lowercased().hasSuffix(".html") else { return nil }
            guard let path = EPUBResourceBudget.resourcePath(item.href, relativeTo: rootFolder) else {
                throw EPUBResourceBudget.BudgetError.unsafePath
            }
            guard allPaths[path.lowercased()] != nil else { throw ParseError.missingText }
            return (path, item.properties)
        }
        guard !paths.isEmpty else { throw ParseError.missingText }

        // 优先使用出版方 EPUB 3 nav（EPUB 2 的 NCX 没有结构化词位时仍回退正文标题）。
        let navItem = package.items.values.first { $0.properties.split(separator: " ").contains("nav") }
        let navFile = navItem.map { resolve($0.href, relativeTo: rootFolder) }
        let publisherTOC: [NavigationEntry]
        if let navFile, let navHTML = try string(navFile) {
            publisherTOC = navEntries(navHTML, file: navFile)
        } else if let ncx = package.items.values.first(where: {
            $0.mediaType.contains("ncx") || $0.href.lowercased().hasSuffix(".ncx")
        }) {
            let ncxFile = resolve(ncx.href, relativeTo: rootFolder)
            if let xml = try string(ncxFile) {
                let parser = EPUBNCXXML()
                parser.parse(xml)
                publisherTOC = parser.nodes.map {
                    NavigationEntry(title: $0.title, href: $0.href,
                                    base: ncxFile, level: $0.level)
                }
            } else { publisherTOC = [] }
        } else { publisherTOC = [] }

        var fullText = ""
        // 已追加的 UTF-16 字符数作为唯一位置游标，禁止在每段拼接后
        // 用 (fullText as NSString).length 重算：长篇 EPUB 否则近似二次方耗时。
        var fullLength = 0
        var headings: [Heading] = []
        var styles: [StyleRange] = []
        var pageBreaks: [Int] = []
        var spineRanges: [EPUBParser.SpineRange] = []
        var pendingLinks: [(index: Int, href: String, base: String)] = []
        var anchors: [String: Int] = [:]
        var starts: [String: Int] = [:]
        var hasNarrative = false
        for (path, properties) in paths {
            try budget.check()
            guard let html = try string(path) else { continue }
            let section = try parseXHTML(html, budget: budget)
            if section.lines.isEmpty { continue }
            let basename = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
            // Apple Books 会显示 spine 中的正文目录页，链接也是书的一部分；
            // 不能把它当成无关数据删除。EPUB 3 nav 若在 spine 中同理保留。
            let isContents = section.isNavigationOnly ||
                ["toc", "nav", "navigation", "contents", "tableofcontents", "目录"].contains(basename) ||
                properties.split(separator: " ").contains("nav")
            // 有些 EPUB 把“卷名 + 卷简介 + 大量章节链接”放在同一个 XHTML。
            // 即便链接密度让它被判为目录页，也不能丢掉卷首的排版信息。
            // 只影响页面断点和样式，不修改目录识别、正文文本或 UTF-16 偏移。
            // 无简介的卷页也可能只包含册名和指向自身的卷目录链接（如第六卷）。
            let volumeSelfLink = section.lines.prefix(6).contains { line in
                guard line.isLink, isMajorVolumeOpening(line.text), let href = line.linkHref else { return false }
                let target = href.components(separatedBy: "#").first ?? ""
                return target.isEmpty || resolve(target, relativeTo:
                    (path as NSString).deletingLastPathComponent).lowercased() == path.lowercased()
            }
            let volumeWithSummary = section.lines.first.map { isMajorVolumeOpening($0.text) && !$0.isLink } == true &&
                section.lines.dropFirst().prefix(5).contains { line in
                    !line.isLink && (isIntroductionHeading(line.text) || line.text.utf16.count >= 45)
                }
            let isVolumeFrontMatter = volumeWithSummary || volumeSelfLink
            if !fullText.isEmpty {
                fullText.append("\n")
                fullLength += 1
            }
            let baseOffset = fullLength
            starts[path.lowercased()] = baseOffset
            for (anchor, local) in section.anchors {
                anchors["\(path.lowercased())#\(anchor)"] = baseOffset + local
            }
            // 正文章节和卷首页面在横向翻页模式强制从新页开始；
            // 卷首 XHTML 纵使混有目录链接，也要保留“卷名 + 简介”的同页布局。
            if baseOffset > 0 && (isVolumeFrontMatter ||
                // 装饰型 XHTML 的第一行常为非标题的“卷名侧签”，不能据此取消章节起页。
                (!isContents && (section.hasPartTitle || section.hasDecoratedChapter ||
                    section.lines.first.map({ $0.isHeading || isHeadingTitle($0.text) }) == true))) {
                pageBreaks.append(baseOffset)
            }
            for (lineIndex, line) in section.lines.enumerated() {
                if fullLength > baseOffset {
                    fullText.append("\n")
                    fullLength += 1
                }
                let at = fullLength
                let count = line.text.utf16.count
                try budget.appendText(units: count + 1)
                fullText.append(line.text)
                fullLength += count
                // 同一个 XHTML 内的独立“第X卷 / 第X部”也是新篇章，
                // 不需要恰好位于新 spine 文件开头；正文目录超链接不强制断页。
                if at > 0 && (!isContents || isVolumeFrontMatter) && !line.isLink &&
                   isMajorVolumeOpening(line.text) {
                    pageBreaks.append(at)
                }
                // 保留目录链接的原样；卷简介只排版成副标题，不冒充独立章节。
                // 导航 headings 的构建仍沿用原有条件，避免修改目录与阅读位置。
                if line.isLink {
                    styles.append(StyleRange(offset: at, length: count, kind: "link"))
                    if let href = line.linkHref {
                        pendingLinks.append((styles.count - 1, href, path))
                    }
                } else if !isContents, let role = line.layoutRole,
                          ["partTitle", "partName", "chapterBadge", "chapterNumber", "chapterName"].contains(role),
                          count <= 100 {
                    styles.append(StyleRange(offset: at, length: count, kind: role))
                } else if isVolumeFrontMatter && volumeSelfLink && lineIndex == 0 &&
                            count <= 100 {
                    // 类似“《某书》之某某（第六册）”的卷首封面说明也作标题显示。
                    styles.append(StyleRange(offset: at, length: count, kind: "chapter"))
                } else if (!isContents || isVolumeFrontMatter) &&
                            isIntroductionHeading(line.text) && count <= 100 {
                    styles.append(StyleRange(offset: at, length: count, kind: "introduction"))
                } else if (!isContents || isVolumeFrontMatter) &&
                            (line.isHeading || isHeadingTitle(line.text)) && count <= 100 {
                    styles.append(StyleRange(offset: at, length: count, kind: "chapter"))
                } else if line.isCentered {
                    styles.append(StyleRange(offset: at, length: count, kind: "centered"))
                } else if line.isStrong {
                    styles.append(StyleRange(offset: at, length: count, kind: "emphasized"))
                }
                if !isContents && (line.isHeading || isHeadingTitle(line.text)) && count <= 100 {
                    headings.append(Heading(title: line.text, offset: at, level: headingLevel(line.text)))
                }
            }
            hasNarrative = true
            spineRanges.append(EPUBParser.SpineRange(
                href: path, startUTF16: baseOffset, lengthUTF16: fullLength - baseOffset))
        }
        guard hasNarrative, !fullText.isEmpty else { throw ParseError.missingText }
        let total = (fullText as NSString).length
        // 目标可能位于后面的 XHTML 文件，必须等整个 spine 读完后解析。
        for link in pendingLinks {
            let pair = link.href.components(separatedBy: "#")
            let targetPath = pair[0].isEmpty ? link.base :
                resolve(pair[0], relativeTo: (link.base as NSString).deletingLastPathComponent)
            let fragment = pair.count > 1
                ? (pair[1].removingPercentEncoding ?? pair[1]) : ""
            let target = (!fragment.isEmpty
                ? anchors["\(targetPath.lowercased())#\(fragment)"] : nil)
                ?? starts[targetPath.lowercased()]
            if let target, target >= 0 && target < total {
                let original = styles[link.index]
                styles[link.index] = StyleRange(offset: original.offset,
                    length: original.length, kind: "link", destination: target)
            }
        }
        var navHeadings: [Heading] = []
        for nav in publisherTOC {
            let relative = nav.href.components(separatedBy: "#")
            let path = relative[0].isEmpty ? nav.base : resolve(relative[0], relativeTo: (nav.base as NSString).deletingLastPathComponent)
            let fragment = relative.count > 1 ? relative[1].removingPercentEncoding ?? relative[1] : ""
            let lookup = path.lowercased()
            let position = (!fragment.isEmpty ? anchors["\(lookup)#\(fragment)"] : nil) ?? starts[lookup]
            guard let position, position >= 0, position < total else { continue }
            navHeadings.append(Heading(title: nav.title, offset: position,
                                       level: headingLevel(nav.title, fallback: nav.level)))
        }
        // 有 EPUB 导航时优先以出版方结构为准，避免纯文本扫描把小说中的引文当章节。
        // 同一正文位置只保留一个标题，避免多个章节勾选/重复定位。
        // 目录数量很大时避免每个正文标题再遍历一次所有目录标题（O(N×M)）。
        let sortedNavOffsets = navHeadings.map(\.offset).sorted()
        func nearPublisherHeading(_ offset: Int) -> Bool {
            var low = 0
            var high = sortedNavOffsets.count
            while low < high {
                let mid = low + (high - low) / 2
                if sortedNavOffsets[mid] < offset { low = mid + 1 }
                else { high = mid }
            }
            return (low < sortedNavOffsets.count && abs(sortedNavOffsets[low] - offset) < 90)
                || (low > 0 && abs(sortedNavOffsets[low - 1] - offset) < 90)
        }
        let combined = navHeadings.isEmpty ? headings :
            navHeadings + headings.filter { !nearPublisherHeading($0.offset) }
        var used = Set<Int>()
        let unique = combined.sorted { $0.offset < $1.offset }.filter { used.insert($0.offset).inserted }
        return Document(text: fullText, headings: unique, styles: styles, pageBreaks: pageBreaks, spineRanges: spineRanges)
    }

    private struct NavigationEntry {
        let title: String
        let href: String
        let base: String
        let level: Int
    }
    private static func navEntries(_ html: String, file: String) -> [NavigationEntry] {
        // 仅取 epub:type="toc" 的 nav 区域，忽略 landmarks/page-list。
        let pattern = #"(?is)<nav\b[^>]*(?:epub:type|type)\s*=\s*["']toc["'][^>]*>(.*?)</nav>"#
        let area: String
        if let match = firstMatch(pattern, in: html), match.numberOfRanges > 1,
           let range = Range(match.range(at: 1), in: html) { area = String(html[range]) }
        else { area = html }
        let chunks = matches(#"(?is)<ol\b[^>]*>|</ol\s*>|<a\b[^>]*href\s*=\s*(["'])(.*?)\1[^>]*>(.*?)</a>"#, in: area)
        var depth = 0
        var out: [NavigationEntry] = []
        for item in chunks {
            let whole = (area as NSString).substring(with: item.range)
            if whole.lowercased().hasPrefix("<ol") { depth += 1; continue }
            if whole.lowercased().hasPrefix("</ol") { depth = max(0, depth - 1); continue }
            guard item.numberOfRanges >= 4, item.range(at: 2).location != NSNotFound,
                  item.range(at: 3).location != NSNotFound else { continue }
            let href = (area as NSString).substring(with: item.range(at: 2))
            let inner = (area as NSString).substring(with: item.range(at: 3))
            let title = cleanText(inner.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression))
            if !title.isEmpty, !href.isEmpty {
                out.append(NavigationEntry(title: title, href: href, base: file, level: max(0, depth - 1)))
            }
        }
        return out
    }

    private struct Line {
        let text: String
        let isHeading: Bool
        let isLink: Bool
        let isCentered: Bool
        let isStrong: Bool
        let linkHref: String?
        // 只保存 EPUB 明确声明的装饰性标题角色；不改变输出正文文字或字符位置。
        let layoutRole: String?
    }
    private struct Section {
        let lines: [Line]
        let anchors: [String: Int]
        let isNavigationOnly: Bool
        let hasPartTitle: Bool
        let hasDecoratedChapter: Bool
    }
    private static func parseXHTML(_ source: String, budget: EPUBResourceBudget) throws -> Section {
        // HTML fallback tokenizer tolerates EPUB 2 documents containing named HTML entities
        // not permitted by strict XML. Inline elements remain continuous; only actual blocks break lines.
        let bodyRange = source.range(of: #"(?is)<body\b[^>]*>"#, options: .regularExpression)
        let fragment = bodyRange.map { String(source[$0.upperBound...]) } ?? source
        let tokens = matches(#"(?s)<!--[\s\S]*?-->|<![^>]*>|<[^>]*>|[^<]+"#, in: fragment)
        var lines: [Line] = []
        var running = ""
        var isHeading = false
        var currentHeading = false
        var lineIsLink = false
        var lineIsCentered = false
        var lineIsStrong = false
        var currentLinkHref: String?
        // 块级与行内标题标签不承担正文分割：同一行最终角色以首个实际文字为准。
        var blockLayoutRole: String?
        var inlineLayoutRole: String?
        var pendingLineRole: String?
        var skipStack: [String] = []
        var alignmentStack: [(tag: String, centered: Bool)] = []
        let blocks: Set<String> = ["p", "div", "section", "article", "li", "blockquote", "ul", "ol", "table", "tr", "dl", "dt", "dd", "figure", "figcaption", "center", "pre", "address"]
        let headings: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]
        let voidTags: Set<String> = ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"]
        var paragraphLinks = 0
        var totalLinks = 0
        var anchors: [String: Int] = [:]
        var currentOffset = 0
        func finish() {
            // 文本 token 已解码；此处只规范空白，不能把字面量 &amp;lt; 再解码。
            let trimmed = running.replacingOccurrences(of: #"[\t\r\n ]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                lines.append(Line(text: trimmed, isHeading: isHeading,
                                  isLink: lineIsLink, isCentered: lineIsCentered,
                                  isStrong: lineIsStrong, linkHref: currentLinkHref,
                                  layoutRole: pendingLineRole))
                currentOffset += trimmed.utf16.count + 1
            }
            running = ""
            lineIsLink = false
            lineIsCentered = false
            lineIsStrong = false
            currentLinkHref = nil
            pendingLineRole = nil
            isHeading = currentHeading
        }
        for (tokenIndex, item) in tokens.enumerated() {
            // 大 XHTML 可能只有一个 spine 文件，不能只在章节边界检查取消/超时。
            if tokenIndex.isMultiple(of: 256) { try budget.check() }
            let token = (fragment as NSString).substring(with: item.range)
            if !token.hasPrefix("<") {
                if skipStack.isEmpty {
                    let text = decodeEntities(token)
                        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    if pendingLineRole == nil && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        pendingLineRole = inlineLayoutRole ?? blockLayoutRole
                    }
                    if running.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        lineIsCentered = alignmentStack.last?.centered ?? false
                    }
                    running.append(text)
                }
                continue
            }
            if token.hasPrefix("<!--") || token.hasPrefix("<!") { continue }
            if token.range(of: #"(?i)^</\s*body"#, options: .regularExpression) != nil { break }
            let closing = token.hasPrefix("</")
            // script/style 内的字符串可包含未闭合标签；结束原始文本元素时必须整段退出。
            if let raw = skipStack.first, raw == "script" || raw == "style",
               token.range(of: "(?i)</\\s*" + raw + "\\s*>", options: .regularExpression) != nil {
                skipStack.removeAll()
                continue
            }
            guard let nameMatch = firstMatch(#"(?i)^</?\s*([a-z0-9:_-]+)"#, in: token) else { continue }
            let fullTag = (token as NSString).substring(with: nameMatch.range(at: 1)).lowercased()
            let tag = fullTag.components(separatedBy: ":").last ?? fullTag
            let selfClosing = token.hasSuffix("/>") || voidTags.contains(tag)
            if !skipStack.isEmpty {
                if closing, let index = skipStack.lastIndex(of: tag) { skipStack.removeSubrange(index...) }
                else if !closing && !selfClosing { skipStack.append(tag) }
                continue
            }
            let inlineStyle = (attribute("style", in: token) ?? "").lowercased()
            let hidden = token.range(of: #"(?i)\shidden(?:\s|=|/?>)"#, options: .regularExpression) != nil ||
                inlineStyle.range(of: #"(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*hidden)\s*(?:!important\s*)?(?:;|$)"#, options: .regularExpression) != nil
            if ["script", "style", "head", "svg", "math", "rt", "rp", "canvas", "video", "audio"].contains(tag) || (!closing && hidden) {
                if !closing && !selfClosing { skipStack.append(tag) }
                continue
            }
            if closing {
                if headings.contains(tag) {
                    finish()
                    currentHeading = false
                    isHeading = false
                } else if blocks.contains(tag) {
                    finish()
                } else if tag == "td" || tag == "th" {
                    // 统一文字模式保留单元格边界，不把相邻数值合并为一个词。
                    running.append(" ")
                }
                if let index = alignmentStack.lastIndex(where: { $0.tag == tag }) {
                    alignmentStack.removeSubrange(index...)
                }
                if ["p", "h1", "h2", "h3", "h4", "h5", "h6"].contains(tag) { blockLayoutRole = nil }
                if tag == "span" { inlineLayoutRole = nil }
                continue
            }
            // 先结束上一段，再设置新段落的语义、锚点和继承样式。
            if blocks.contains(tag) || headings.contains(tag) || tag == "br" { finish() }
            if headings.contains(tag) { currentHeading = true; isHeading = true }
            if blocks.contains(tag) || headings.contains(tag) {
                var centered = alignmentStack.last?.centered ?? false
                let declared = firstMatch(#"(?:^|;)\s*text-align\s*:\s*(center|left|right|justify|start|end)\b"#, in: inlineStyle)
                    .map { (inlineStyle as NSString).substring(with: $0.range(at: 1)) }
                    ?? attribute("align", in: token)?.lowercased()
                if let declared { centered = declared == "center" }
                else if tag == "center" || (attribute("class", in: token) ?? "").lowercased().split(separator: " ").contains("center") { centered = true }
                if !selfClosing { alignmentStack.append((tag, centered)) }
            }
            if let id = attribute("id", in: token), !id.isEmpty {
                anchors[id] = currentOffset + running.utf16.count
            }
            if tag == "a" {
                totalLinks += 1
                paragraphLinks += 1
                lineIsLink = true
                if currentLinkHref == nil { currentLinkHref = attribute("href", in: token) }
            }
            if tag == "b" || tag == "strong" { lineIsStrong = true }
            // 特殊 EPUB 的版面标签只影响显示样式，不删除装饰文字，也不改变偏移。
            // 未标注这些 class 的 EPUB（例如《茅山后裔》）完全沿用原有解析路径。
            // 普通正文中的 <p> 极多；仅对相关、且确实带 class 的标签分析属性。
            // 避免每个段落都重新编译正则，影响长篇 EPUB 导入速度。
            if ["h1", "h2", "p", "span"].contains(tag) {
                let classes: Set<String>
                if token.range(of: "class", options: .caseInsensitive) != nil {
                    classes = Set((attribute("class", in: token) ?? "")
                        .lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init))
                } else {
                    classes = []
                }
                if tag == "h1" && classes.contains("part-title") {
                    blockLayoutRole = "partTitle"
                } else if tag == "h2" && classes.contains("chapter-title") {
                    blockLayoutRole = "chapterNumber"
                } else if tag == "p" && classes.contains("chapter-head") {
                    blockLayoutRole = "chapterBadge"
                } else if tag == "span" {
                    if classes.contains("chapter-title-name") {
                        inlineLayoutRole = "chapterName"
                    } else if classes.contains("chapter-title-number") {
                        inlineLayoutRole = "chapterNumber"
                    } else if blockLayoutRole == "partTitle" {
                        inlineLayoutRole = "partName"
                    }
                }
            }
        }
        finish()
        let textSize = lines.reduce(0) { $0 + $1.text.utf16.count }
        let chapterLike = lines.filter { isHeadingTitle($0.text) }.count
        let headingDensity = Double(chapterLike) / Double(max(1, lines.count))
        let navOnly = (totalLinks >= 7 && textSize < 10000 &&
            (headingDensity > 0.45 ||
             (totalLinks > max(8, lines.count / 2) && textSize < 1500))) ||
            (lines.count >= 9 && headingDensity >= 0.72 && textSize < 12000)
        _ = paragraphLinks
        return Section(lines: lines, anchors: anchors, isNavigationOnly: navOnly,
                       hasPartTitle: lines.contains { $0.layoutRole == "partTitle" || $0.layoutRole == "partName" },
                       hasDecoratedChapter: lines.contains { $0.layoutRole == "chapterNumber" || $0.layoutRole == "chapterName" })
    }

    private static func isMajorVolumeOpening(_ line: String) -> Bool {
        let title = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title.utf16.count <= 70, !title.contains("简介"),
              !title.contains("目录"), !title.contains("内容提要") else { return false }
        // “第一部 撞客 第一章 ...”是复合的章标题，不是新的“部”扉页。
        // 不在该行额外插入卷级断页，真实章首由 XHTML 文件边界负责。
        if title.range(of: #"第[一二三四五六七八九十百千万零〇两0-9]+[章回节篇]"#,
                       options: .regularExpression) != nil { return false }
        return title.range(of:
            #"^(?:第[一二三四五六七八九十百千万零〇两0-9]+[卷部]|卷[一二三四五六七八九十0-9]+|Part\s*[IVX0-9]+)(?:[\s：:·—-]+[^\n]{1,45})?$"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func isIntroductionHeading(_ line: String) -> Bool {
        let title = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title.utf16.count <= 80 else { return false }
        return title.range(of:
            #"^(?:(?:第[一二三四五六七八九十百千万零〇两0-9]+[卷部章回节篇]|卷[一二三四五六七八九十0-9]+)[^\n]{0,50}简介|(?:本卷|本章|章节|内容|作品)简介)[:：]?$"#,
            options: .regularExpression) != nil
    }

    private static func headingLevel(_ title: String, fallback: Int = 1) -> Int {
        title.range(of: #"^(?:第[一二三四五六七八九十百千万零〇两0-9]+[卷部]|卷[一二三四五六七八九十0-9]+|Part\s+[0-9IVX]+)"#,
                    options: [.regularExpression, .caseInsensitive]) != nil ? 0 : 1
    }
    private static func isHeadingTitle(_ title: String) -> Bool {
        title.utf16.count < 85 && title.range(of:
            #"^(?:第[一二三四五六七八九十百千万零〇两0-9]+[卷部章回节篇]|卷[一二三四五六七八九十0-9]+|序章|楔子|前言|后记|尾声|终章|Chapter\s*\d+|Part\s*[IVX0-9]+)"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }
    private static func cleanText(_ s: String) -> String {
        decodeEntities(s).replacingOccurrences(of: #"[\t\r\n ]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static func decodeEntities(_ s: String) -> String {
        // 不含 HTML 实体时直接返回，避免每段文本反复运行正则。
        guard s.contains("&") else { return s }
        let names: [String: String] = ["nbsp":" ", "amp":"&", "lt":"<", "gt":">", "quot":"\"",
                                       "apos":"'", "hellip":"…", "mdash":"—", "ndash":"–",
                                       "ldquo":"“", "rdquo":"”", "lsquo":"‘", "rsquo":"’",
                                       "bull":"•", "copy":"©"]
        return matches(#"&(#(?:x[0-9a-fA-F]+|[0-9]+)|[a-zA-Z]+);"#, in: s).reversed().reduce(s) { result, match in
            let entity = (s as NSString).substring(with: match.range(at: 1))
            var replacement = names[entity]
            if entity.hasPrefix("#") {
                let value = String(entity.dropFirst())
                let radix = value.lowercased().hasPrefix("x") ? 16 : 10
                let digits = radix == 16 ? String(value.dropFirst()) : value
                replacement = UInt32(digits, radix: radix).flatMap(UnicodeScalar.init).map(String.init)
            }
            guard let replacement, let r = Range(match.range, in: result) else { return result }
            var next = result
            next.replaceSubrange(r, with: replacement)
            return next
        }
    }
    private static func attribute(_ name: String, in tag: String) -> String? {
        let safe = NSRegularExpression.escapedPattern(for: name)
        let pattern = #"(?i)\b"# + safe + #"\s*=\s*(["'])(.*?)\1"#
        guard let found = firstMatch(pattern, in: tag), found.numberOfRanges > 2 else { return nil }
        return (tag as NSString).substring(with: found.range(at: 2))
    }
    private static func firstMatch(_ pattern: String, in s: String) -> NSTextCheckingResult? {
        guard let regex = EPUBRegexCache.shared.get(pattern) else { return nil }
        return regex.firstMatch(in: s, range: NSRange(location: 0, length: s.utf16.count))
    }
    private static func matches(_ pattern: String, in s: String) -> [NSTextCheckingResult] {
        guard let regex = EPUBRegexCache.shared.get(pattern) else { return [] }
        return regex.matches(in: s, range: NSRange(location: 0, length: s.utf16.count))
    }
}

/// iOS 正则缓存：每个 token/标题复用编译结果，不引入额外第三方依赖。
private final class EPUBRegexCache: @unchecked Sendable {
    static let shared = EPUBRegexCache()
    private let lock = NSLock()
    private var items: [String: NSRegularExpression] = [:]
    private init() {}
    func get(_ pattern: String) -> NSRegularExpression? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = items[pattern] { return cached }
        guard let compiled = try? NSRegularExpression(pattern: pattern) else { return nil }
        items[pattern] = compiled
        return compiled
    }
}

private final class EPUBPackageXML: NSObject, XMLParserDelegate {
    struct Item { let href: String; let mediaType: String; let properties: String }
    var rootFile = ""
    var items: [String: Item] = [:]
    var spine: [String] = []
    func parse(_ xml: String) {
        guard let data = xml.data(using: .utf8) else { return }
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
        _ = parser.parse()
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String]) {
        let element = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        if element == "rootfile", let path = attributes["full-path"] { rootFile = path }
        if element == "item", let id = attributes["id"], let href = attributes["href"] {
            items[id] = Item(href: href, mediaType: attributes["media-type"] ?? "", properties: attributes["properties"] ?? "")
        }
        if element == "itemref", let idref = attributes["idref"], attributes["linear"] != "no" { spine.append(idref) }
    }
}

// EPUB 2 fallback: navMap/navPoint points into the same OPF spine as EPUB 3 toc.xhtml.
private final class EPUBNCXXML: NSObject, XMLParserDelegate {
    struct Node { var title: String; var href: String; let level: Int }
    var nodes: [Node] = []
    private var nesting: [Int] = []
    private var readingLabel = false
    private var insideNavLabel = false
    func parse(_ xml: String) {
        guard let bytes = xml.data(using: .utf8) else { return }
        let parser = XMLParser(data: bytes)
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
        _ = parser.parse()
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String]) {
        let tag = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        switch tag {
        case "navpoint":
            nodes.append(Node(title: "", href: "", level: nesting.count))
            nesting.append(nodes.count - 1)
        case "navlabel": insideNavLabel = !nesting.isEmpty
        case "text": readingLabel = insideNavLabel
        case "content":
            if let index = nesting.last { nodes[index].href = attributes["src"] ?? "" }
        default: break
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if readingLabel, let index = nesting.last { nodes[index].title += string }
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let tag = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        if tag == "text" { readingLabel = false }
        if tag == "navlabel" { insideNavLabel = false }
        if tag == "navpoint" { _ = nesting.popLast() }
    }
}

