import Foundation

/// TXT 统一加载路径。解码、换行归一、章节扫描全部在后台执行。
/// EPUBParser.Document 只作为共享 TextKit 的输入结构；不会解析 TXT 为 EPUB。
struct MacTXTDocumentBox: @unchecked Sendable {
    let document: EPUBParser.Document
    let encodingName: String
}

/// 文件签名避免同名 TXT 被替换后使用旧缓存。
private struct MacTXTFileStamp: Equatable {
    let bytes: Int64
    let modifiedAt: Date

    init(url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        modifiedAt = (attributes[.modificationDate] as? Date) ?? .distantPast
    }
}

actor MacTXTService {
    static let shared = MacTXTService()

    private var cachedURL: URL?
    private var cachedStamp: MacTXTFileStamp?
    private var cachedDocument: MacTXTDocumentBox?

    func load(from url: URL) async throws -> MacTXTDocumentBox {
        try Task.checkCancellation()
        let file = url.standardizedFileURL
        let stamp = try MacTXTFileStamp(url: file)
        if cachedURL == file, cachedStamp == stamp, let cachedDocument { return cachedDocument }

        let result = try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            // 映射文件，避免 Data(contentsOf:) 在解码前复制完整文件数据。
            let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
            let decoded = try TextEncodingDetector.decode(bytes)
            try Task.checkCancellation()
            let raw = decoded.text
            let normalized: String
            if raw.contains("\r") {
                normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
            } else {
                normalized = raw
            }
            let headings = try MacTXTChapterIndexer.scan(normalized)
            try Task.checkCancellation()
            let styles = headings.map {
                EPUBParser.StyleRange(offset: $0.offset,
                    length: ($0.title as NSString).length, kind: "chapter")
            }
            return MacTXTDocumentBox(
                document: EPUBParser.Document(text: normalized, headings: headings,
                    styles: styles, pageBreaks: []),
                encodingName: decoded.encodingName)
        }.value
        try Task.checkCancellation()

        // 超长 TXT 不保留第二个常驻副本，防止内存膨胀；单本小书只缓存一份。
        if stamp.bytes <= 24 * 1024 * 1024 {
            cachedURL = file
            cachedStamp = stamp
            cachedDocument = result
        } else {
            cachedURL = nil
            cachedStamp = nil
            cachedDocument = nil
        }
        return result
    }
}

/// 以 UTF-16 偏移建立目录；严格保持原文（不会插入页眉、标题或换行）。
enum MacTXTChapterIndexer {
    private static let headerPattern = try! NSRegularExpression(
        pattern: #"^[ \t　]*(?:第[零一二三四五六七八九十百千万两\d０-９]+[卷部篇章节回集][^\r\n]{0,58}|(?:序章|序言|前言|楔子|引子|尾声|后记|终章)(?:[^\r\n]{0,30})|(?:Chapter|CHAPTER)[ \t]+\d+[^\r\n]{0,55})[ \t　]*$"#,
        options: [])

    static func scan(_ text: String) throws -> [EPUBParser.Heading] {
        let source = text as NSString
        var result: [EPUBParser.Heading] = []
        result.reserveCapacity(min(1024, max(1, source.length / 15000)))
        var cursor = 0
        var lineNumber = 0
        while cursor < source.length {
            if (lineNumber & 1023) == 0 { try Task.checkCancellation() }
            var start = 0, end = 0, contentEnd = 0
            source.getLineStart(&start, end: &end, contentsEnd: &contentEnd,
                                for: NSRange(location: cursor, length: 0))
            guard end > cursor else { break }
            let length = contentEnd - start
            if length > 0 && length <= 82 && result.count < 20_000 {
                let line = source.substring(with: NSRange(location: start, length: length))
                let candidate = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.hasPrefix("第") || candidate.hasPrefix("序") || candidate.hasPrefix("前") ||
                   candidate.hasPrefix("楔") || candidate.hasPrefix("引") ||
                   candidate.hasPrefix("尾") || candidate.hasPrefix("后") ||
                   candidate.hasPrefix("终") || candidate.lowercased().hasPrefix("chapter") {
                    let r = NSRange(location: 0, length: (line as NSString).length)
                    if headerPattern.firstMatch(in: line, range: r) != nil {
                        let leading = (line as NSString).range(of: candidate).location
                        let offset = start + (leading == NSNotFound ? 0 : leading)
                        result.append(.init(title: candidate, offset: offset,
                            level: candidate.contains("卷") || candidate.contains("部") ? 0 : 1))
                    }
                }
            }
            cursor = end
            lineNumber += 1
        }
        return result
    }
}
