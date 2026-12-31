import Foundation
import XCTest
@testable import ReaderMac

final class MacTXTReaderTests: XCTestCase {
    func testChapterOffsetsRemainUTF16AndCacheIsValid() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("reader-chapters-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        let input = "前言\r\n🎉你好\r\n第一章 启程\r\n第一段。\r\n第二章 归来\r\n第二段。"
        try Data(input.utf8).write(to: url)
        let result = try await MacTXTService.shared.load(from: url)
        let same = try await MacTXTService.shared.load(from: url)
        XCTAssertEqual(result.document.text, same.document.text)
        XCTAssertEqual(result.document.headings.map(\.title), ["前言", "第一章 启程", "第二章 归来"])
        let source = result.document.text as NSString
        for heading in result.document.headings {
            XCTAssertEqual(source.substring(with: NSRange(location: heading.offset,
                length: (heading.title as NSString).length)), heading.title)
        }
        XCTAssertFalse(result.document.text.contains("\r"))
    }

    func testFrontMatterHeadingsPassFastFilter() throws {
        let titles = ["序章", "序言", "前言", "楔子", "引子", "尾声", "后记", "终章", "Chapter 1"]
        let text = titles.map { "　 " + $0 + "\n普通正文。" }.joined(separator: "\n")
        let headings = try MacTXTChapterIndexer.scan(text)
        XCTAssertEqual(headings.map(\.title), titles)
        let source = text as NSString
        for heading in headings {
            XCTAssertEqual(source.substring(with: NSRange(location: heading.offset, length: (heading.title as NSString).length)), heading.title)
        }
    }

    func testLargeTXTIndexHasBoundedChapterCount() throws {
        let text = "第一卷 起点\n" + String(repeating: "这是普通的 TXT 小说自然段。\n", count: 100_000)
        let chapters = try MacTXTChapterIndexer.scan(text)
        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(chapters[0].offset, 0)
    }

    func testLegacyBig5AndGBKRemainReadable() throws {
        let big5 = Data([0xC1, 0x63, 0xC5, 0xE9, 0xA4, 0xA4, 0xA4, 0xE5])
        XCTAssertEqual(try TextEncodingDetector.decode(big5).text, "繁體中文")
        let gbk = Data([0xD6, 0xD0, 0xCE, 0xC4])
        XCTAssertEqual(try TextEncodingDetector.decode(gbk).text, "中文")
    }
}
