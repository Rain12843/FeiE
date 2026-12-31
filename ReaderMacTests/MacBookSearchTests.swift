import XCTest
@testable import ReaderMac

final class MacBookSearchTests: XCTestCase {
    func testResultsMapUTF16ChaptersAndGroupMatchesWithinParagraph() {
        let text = "序言😀关键字。\n第一章\n这一段有关键词，关键词重复。\n第二章\n😀关键词位于第二章。"
        let ns = text as NSString
        let chapters = [MacEPUBChapter(id: 0, title: "第一章", offset: ns.range(of: "第一章").location),
                        MacEPUBChapter(id: 1, title: "第二章", offset: ns.range(of: "第二章").location)]
        let result = MacBookSearch.find("关键词", in: text, chapters: chapters)
        XCTAssertEqual(result.hits.map(\.chapter), ["第一章", "第二章"])
        XCTAssertEqual(result.hits[0].paragraph, "这一段有关键词，关键词重复。")
        XCTAssertEqual(ns.substring(with: result.hits[1].range), "关键词")
        XCTAssertEqual(result.hits[1].range.location, ns.range(of: "关键词", options: .backwards).location)
        XCTAssertFalse(result.limited)
        XCTAssertEqual(MacBookSearch.find("关键字", in: text, chapters: chapters).hits.first?.chapter, "正文")
    }

    func testEmptyCaseInsensitiveAndResultLimit() {
        XCTAssertTrue(MacBookSearch.find(" \n", in: "text", chapters: []).hits.isEmpty)
        let result = MacBookSearch.find("READ", in: "read once\r\nRead twice\r\nREAD three", chapters: [], limit: 2)
        XCTAssertEqual(result.hits.count, 2)
        XCTAssertTrue(result.limited)
        XCTAssertEqual(result.hits[1].paragraph, "Read twice")
        XCTAssertFalse(MacBookSearch.find("read", in: "read\nread", chapters: [], limit: 2).limited)
    }

    func testLongParagraphPreviewIncludesMatchAndComposedCharacters() {
        let text = String(repeating: "😀", count: 1000) + "目标关键词" + String(repeating: "尾", count: 1000)
        let hit = MacBookSearch.find("目标关键词", in: text, chapters: []).hits[0]
        XCTAssertTrue(hit.paragraph.contains("目标关键词"))
        XCTAssertTrue(hit.paragraph.hasPrefix("…"))
        XCTAssertTrue(hit.paragraph.hasSuffix("…"))
        XCTAssertLessThan((hit.paragraph as NSString).length, 810)
        XCTAssertFalse(hit.paragraph.contains("�"))
        XCTAssertEqual(hit.range.location, 2000)
    }
}
