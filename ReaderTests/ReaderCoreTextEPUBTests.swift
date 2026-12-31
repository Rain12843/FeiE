import XCTest
import SwiftUI
@testable import Reader

/// EPUB 分页回归：禁止再使用 WebKit 的页码/滚动状态作为 iOS 阅读位置。
final class ReaderCoreTextEPUBTests: XCTestCase {
    private let sample: String = {
        let part = "第一章 第一节\n" + (0..<160).map { i in
            "第\(i)段中文阅读测试：书签、朗读高亮和分页必须使用同一个 UTF-16 坐标。🙂结束。"
        }.joined(separator: "\n")
        return part + "\n第二章\n" + part
    }()

    func testPageSlicesReconstituteEveryUTF16Character() {
        let book = ReaderPaginator.paginate(
            text: sample, size: 21, width: 330, height: 590, dark: false,
            publisherLayout: true
        )
        XCTAssertGreaterThan(book.pages.count, 2)
        XCTAssertEqual(book.totalLength, (sample as NSString).length)
        XCTAssertEqual(book.pages.first?.offset, 0)
        XCTAssertEqual(book.pages.map(\.plainText).joined(), sample)
        for (index, page) in book.pages.enumerated() {
            let next = index + 1 < book.pages.count
                ? book.pages[index + 1].offset : book.totalLength
            XCTAssertEqual(next - page.offset, (page.plainText as NSString).length)
        }
    }

    func testFontReflowPreservesOriginalTextAnchor() {
        let offset = (sample as NSString).length / 3
        let small = ReaderPaginator.paginate(
            text: sample, size: 17, width: 320, height: 590, dark: false,
            publisherLayout: true
        )
        let large = ReaderPaginator.paginate(
            text: sample, size: 28, width: 320, height: 590, dark: false,
            publisherLayout: true
        )
        func contains(_ pages: [ReadingPage], offset: Int) -> Bool {
            pages.enumerated().contains { i, page in
                let end = i + 1 < pages.count ? pages[i + 1].offset : (sample as NSString).length
                return page.offset <= offset && offset < end
            }
        }
        XCTAssertTrue(contains(small.pages, offset: offset))
        XCTAssertTrue(contains(large.pages, offset: offset))
    }

    func testModeValuesAndPersistedChoice() {
        XCTAssertEqual(ReaderPageEffect.slide.rawValue, "slide")
        XCTAssertEqual(ReaderPageEffect.fade.rawValue, "fade")
        XCTAssertEqual(ReaderPageEffect.scroll.rawValue, "scroll")
        let key = "Reader.CoreTextModeTest.\(UUID().uuidString)"
        let settings = UserDefaults.standard
        defer { settings.removeObject(forKey: key) }
        for effect: ReaderPageEffect in [.slide, .fade, .scroll, .slide] {
            settings.set(effect.rawValue, forKey: key)
            XCTAssertEqual(ReaderPageEffect(rawValue: settings.string(forKey: key) ?? ""), effect)
        }
    }

    func testParagraphHighlightUsesOriginalUTF16Range() {
        let text = "第一段有文字。\n第二段会高亮🙂。\n第三段不会同时高亮。" as NSString
        let position = text.range(of: "会高亮").location
        guard let range = ReaderParagraphRange.at(position, in: text) else {
            XCTFail("应当定位当前自然段")
            return
        }
        let selected = text.substring(with: range)
        XCTAssertTrue(selected.contains("第二段"))
        XCTAssertFalse(selected.contains("第一段"))
        XCTAssertFalse(selected.contains("第三段"))
    }
}
