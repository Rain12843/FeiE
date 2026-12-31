import Foundation
import CryptoKit

/// 跨 iOS/macOS 的 EPUB 稳定锚点。flatUTF16 是回退值，不能跨不同解析版本直接使用。
struct ReaderEPUBLocator: Codable, Equatable {
    var version: Int = 1
    var bookDigest: String
    var spineHref: String
    var spineIndex: Int
    var localUTF16: Int
    var chapterProgress: Double
    var quote: String
    var prefix: String
    var suffix: String
    var flatUTF16: Int
    // DOM 精准锚点：相对 body 的 childNodes 路径，偏移以 JS UTF-16 计数。
    // 旧 v1 书签不包含这两个字段，Optional 可向后兼容。
    var domPath: String? = nil
    var domOffset: Int? = nil
}

/// 保留出版方 spine 的文件身份，并使用短文本引文在重排后再定位。
/// 内容相同的文件在两个设备上的 SHA-256 完全一致；BookItem UUID 不必一致。
struct ReaderEPUBLocatorMapper {
    let document: EPUBParser.Document
    let digest: String

    static func digest(for url: URL) throws -> String {
        guard let stream = InputStream(url: url) else { throw CocoaError(.fileReadNoSuchFile) }
        stream.open()
        defer { stream.close() }
        var sha = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n < 0 { throw stream.streamError ?? CocoaError(.fileReadUnknown) }
            if n == 0 { break }
            sha.update(data: Data(buffer[0..<n]))
        }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func segment(at offset: Int) -> (Int, EPUBParser.SpineRange)? {
        let ranges = document.spineRanges
        guard !ranges.isEmpty else { return nil }
        let safe = max(0, offset)
        var low = 0, high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if ranges[mid].startUTF16 <= safe { low = mid + 1 } else { high = mid }
        }
        let index = max(0, low - 1)
        return (index, ranges[index])
    }

    func locator(at offset: Int) -> ReaderEPUBLocator {
        let text = document.text as NSString
        let safe = max(0, min(offset, max(0, text.length - 1)))
        let (index, range) = segment(at: safe) ??
            (0, EPUBParser.SpineRange(href: "", startUTF16: 0, lengthUTF16: text.length))
        // 旧缓存/损坏元数据的范围不能越过真实 NSString；先做减法限界，避免整数加法溢出。
        let sectionStart = min(text.length, max(0, range.startUTF16))
        let sectionLength = min(text.length - sectionStart, max(0, range.lengthUTF16))
        let sectionEnd = sectionStart + sectionLength
        let position = sectionLength > 0 ? min(max(sectionStart, safe), sectionEnd - 1) : safe
        let local = min(sectionLength, max(0, position - sectionStart))
        let quoteLength = sectionLength > 0 ? min(44, sectionEnd - position) : 0
        let prior = sectionLength > 0 ? min(24, position - sectionStart) : 0
        let after = sectionLength > 0 ? min(24, sectionEnd - position - quoteLength) : 0
        return ReaderEPUBLocator(bookDigest: digest, spineHref: range.href,
            spineIndex: index, localUTF16: local,
            chapterProgress: Double(local) / Double(max(1, sectionLength)),
            quote: quoteLength > 0 ? text.substring(with: NSRange(location: position, length: quoteLength)) : "",
            prefix: prior > 0 ? text.substring(with: NSRange(location: position - prior, length: prior)) : "",
            suffix: after > 0 ? text.substring(with: NSRange(location: position + quoteLength, length: after)) : "",
            flatUTF16: position)
    }

    /// 优先同一 spine 内匹配引文，并用原章节位置消解重复；查不到时显式降级到章节比例。
    func resolve(_ locator: ReaderEPUBLocator) -> (offset: Int, exact: Bool)? {
        guard locator.bookDigest == digest else { return nil }
        let text = document.text as NSString
        guard text.length > 0 else { return nil }
        let idx = document.spineRanges.firstIndex { $0.href.caseInsensitiveCompare(locator.spineHref) == .orderedSame }
        let foundIndex = idx ?? (document.spineRanges.indices.contains(locator.spineIndex) ? locator.spineIndex : nil)
        guard let foundIndex else {
            return (min(max(0, locator.flatUTF16), text.length - 1), false)
        }
        let range = document.spineRanges[foundIndex]
        let begin = min(text.length, max(0, range.startUTF16))
        let length = min(text.length - begin, max(0, range.lengthUTF16))
        guard length > 0 else {
            return (min(max(0, locator.flatUTF16), text.length - 1), false)
        }
        let end = begin + length
        let ratio = locator.chapterProgress.isFinite ? min(1, max(0, locator.chapterProgress)) : 0
        let fallback = begin + min(length - 1, Int(Double(length) * ratio))
        let expected = begin + min(length - 1, max(0, locator.localUTF16))
        if !locator.quote.isEmpty {
            let needleLength = (locator.quote as NSString).length
            if end - begin >= needleLength {
                var search = begin
                var attempts = 0
                var best: (offset: Int, score: Int)?
                while search <= end - needleLength {
                    let hit = text.range(of: locator.quote, options: [], range: NSRange(location: search, length: end - search))
                    guard hit.location != NSNotFound else { break }
                    var score = abs(hit.location - expected)
                    if !locator.prefix.isEmpty {
                        let n = (locator.prefix as NSString).length
                        if hit.location >= n && text.substring(with: NSRange(location: hit.location - n, length: n)) == locator.prefix { score -= 100000 }
                    }
                    if best == nil || score < best!.score { best = (hit.location, score) }
                    search = hit.location + max(1, hit.length)
                    attempts += 1
                    if attempts >= 128 { break }
                }
                if let best { return (best.offset, true) }
            }
        }
        // XHTML text nodes and parsed paragraphs have different whitespace boundaries.
        // Match without layout whitespace, then map back to original UTF-16 coordinates.
        if let hit = Self.matchIgnoringLayoutWhitespace(text: text, begin: begin, length: length,
                quote: locator.quote, prefix: locator.prefix, expected: expected) {
            return (hit, true)
        }
        return (fallback, false)
    }

    private static func matchIgnoringLayoutWhitespace(text: NSString, begin: Int, length: Int,
            quote: String, prefix: String, expected: Int) -> Int? {
        func compact(_ value: String) -> (units: [UInt16], offsets: [Int]) {
            var units: [UInt16] = [], offsets: [Int] = []
            for (index, unit) in value.utf16.enumerated() {
                if unit == 0x200B || unit == 0x00AD { continue }
                if let scalar = UnicodeScalar(unit), CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
                units.append(unit); offsets.append(index)
            }
            return (units, offsets)
        }
        let needle = compact(quote).units
        guard !needle.isEmpty else { return nil }
        let haystack = compact(text.substring(with: NSRange(location: begin, length: length)))
        let prior = compact(prefix).units
        let normalized = NSString(characters: haystack.units, length: haystack.units.count)
        let searchText = String(decoding: needle, as: UTF16.self)
        var cursor = 0, best: (offset: Int, score: Int)?
        while cursor < normalized.length {
            let match = normalized.range(of: searchText, range: NSRange(location: cursor, length: normalized.length - cursor))
            guard match.location != NSNotFound else { break }
            let offset = begin + haystack.offsets[match.location]
            var score = abs(offset - expected)
            if !prior.isEmpty, match.location >= prior.count,
               Array(haystack.units[(match.location-prior.count)..<match.location]) == prior { score -= 100000 }
            if best == nil || score < best!.score { best = (offset, score) }
            cursor = match.location + max(1, match.length)
        }
        return best?.offset
    }
}

/// 本地阅读位置记录；保持 v1 Codable 格式与 UserDefaults 键不变，兼容旧版本。
/// 不访问 iCloud，也不再执行网络同步或跨设备合并。
struct ReaderEPUBSyncRecord: Codable {
    var locator: ReaderEPUBLocator
    var modified: TimeInterval
}

enum ReaderEPUBLocationStore {
    private static func key(_ digest: String) -> String { "ReaderEPUB.locator.v1.\(digest)" }

    static func save(_ locator: ReaderEPUBLocator) {
        let record = ReaderEPUBSyncRecord(locator: locator, modified: Date().timeIntervalSince1970)
        guard let data = try? JSONEncoder().encode(record) else { return }
        UserDefaults.standard.set(data, forKey: key(locator.bookDigest))
    }

    static func latest(digest: String) -> ReaderEPUBLocator? {
        guard let data = UserDefaults.standard.data(forKey: key(digest)),
              let record = try? JSONDecoder().decode(ReaderEPUBSyncRecord.self, from: data),
              record.locator.bookDigest == digest else { return nil }
        return record.locator
    }
}

/// 本地书签；保留历史书签的键与数据结构，不再从云端拉取或上传。
enum ReaderEPUBBookmarkStore {
    private static func key(_ digest: String) -> String { "ReaderEPUB.bookmarks.v1.\(digest)" }

    static func list(digest: String) -> [ReaderEPUBLocator] {
        guard let data = UserDefaults.standard.data(forKey: key(digest)),
              let local = try? JSONDecoder().decode([ReaderEPUBLocator].self, from: data) else { return [] }
        return Array(local.filter { $0.bookDigest == digest }.prefix(80))
    }

    static func replace(digest: String, with items: [ReaderEPUBLocator]) {
        let safe = Array(items.filter { $0.bookDigest == digest }.prefix(80))
        guard let data = try? JSONEncoder().encode(safe) else { return }
        UserDefaults.standard.set(data, forKey: key(digest))
    }

    static func mergeLegacy(_ positions: [Int], using mapper: ReaderEPUBLocatorMapper) {
        guard !positions.isEmpty else { return }
        var items = list(digest: mapper.digest)
        for offset in positions {
            let loc = mapper.locator(at: offset)
            if !items.contains(where: { $0.spineHref == loc.spineHref && abs($0.localUTF16 - loc.localUTF16) < 24 }) {
                items.append(loc)
            }
        }
        replace(digest: mapper.digest, with: items)
    }

    static func toggle(_ locator: ReaderEPUBLocator) {
        var items = list(digest: locator.bookDigest)
        if let index = items.firstIndex(where: {
            $0.spineHref == locator.spineHref && abs($0.localUTF16 - locator.localUTF16) < 24
        }) { items.remove(at: index) }
        else { items.append(locator) }
        replace(digest: locator.bookDigest, with: items)
    }
}
