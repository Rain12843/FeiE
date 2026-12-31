import XCTest
@testable import ReaderMac

final class ReaderParagraphRangeTests: XCTestCase {
    func testParagraphIncludesAllCharactersNotOnlyOneWord() {
        let raw = "第一段开始，包含若干词。\n第二段含有 **强调** 内容。\n" as NSString
        let location = raw.range(of: "若干词").location
        let span = ReaderParagraphRange.at(location, in: raw)!
        XCTAssertEqual(raw.substring(with: span), "第一段开始，包含若干词。")
    }

    func testUTF16AndCRLF() {
        let raw = "😀首段文字\r\n这里是第二自然段。\r\n" as NSString
        let location = raw.range(of: "第二自然段").location
        let span = ReaderParagraphRange.at(location, in: raw)!
        XCTAssertEqual(raw.substring(with: span), "这里是第二自然段。")
    }

    func testClampedIndex() {
        let raw = "结尾段。" as NSString
        XCTAssertEqual(ReaderParagraphRange.at(500, in: raw)?.length, raw.length)
        XCTAssertNil(ReaderParagraphRange.at(0, in: "" as NSString))
    }
}
