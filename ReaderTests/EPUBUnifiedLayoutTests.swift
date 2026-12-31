import XCTest
import ZIPFoundation
import CoreFoundation
import UIKit
@testable import Reader

final class EPUBUnifiedLayoutTests: XCTestCase {
    private func document(_ body: String, encoding: String.Encoding = .utf8) throws -> EPUBParser.Document {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let archive = try Archive(url: url, accessMode: .create)
            let files = [("book.opf", "<package><manifest><item id='c' href='c.xhtml' media-type='application/xhtml+xml'/></manifest><spine><itemref idref='c'/></spine></package>"),
                         ("c.xhtml", "<html><body>" + body + "</body></html>")]
            for (path, text) in files {
                let bytes = try XCTUnwrap(text.data(using: path == "c.xhtml" ? encoding : .utf8))
                try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count)) { offset, size in
                    bytes.subdata(in: Int(offset)..<(Int(offset) + size))
                }
            }
        }
        return try EPUBParser.readDocument(from: url)
    }

    func testLegacyChineseAndUTF16TextRemainReadable() throws {
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        for encoding in [gb, .utf16LittleEndian, .utf16BigEndian] {
            let doc = try document("<p>中文正文不能乱码。</p>", encoding: encoding)
            XCTAssertEqual(doc.text, "中文正文不能乱码。")
        }
    }

    func testFigureCaptionsAndNestedTextAreNotDiscarded() throws {
        let doc = try document("<p>正文开始。</p><figure><img src='photo.jpg'/><figcaption>图一：山川。</figcaption><blockquote><p>图中说明正文。</p></blockquote></figure><p>正文结束。</p>")
        XCTAssertEqual(doc.text.components(separatedBy: "\n").filter { !$0.isEmpty }, ["正文开始。", "图一：山川。", "图中说明正文。", "正文结束。"])
    }

    func testTableCellsAndDefinitionBlocksRemainDistinct() throws {
        let doc = try document("<table><tr><th>名称</th><th>数值</th></tr><tr><td>甲</td><td>12</td></tr></table><dl><dt>术语</dt><dd>解释内容。</dd></dl>")
        XCTAssertFalse(doc.text.contains("名称数值"))
        XCTAssertFalse(doc.text.contains("甲12"))
        XCTAssertTrue(doc.text.contains("术语\n解释内容。"))
        for text in ["名称", "数值", "甲", "12", "术语", "解释内容。"] { XCTAssertTrue(doc.text.contains(text)) }
    }

    func testCenteredParagraphAndContainerInheritance() throws {
        let doc = try document("<p style='text-align: center'>独立居中</p><div style='text-align:center'><p>继承居中</p><p style='text-align:left'>左对齐正文</p></div><p>普通正文</p>")
        let ns = doc.text as NSString
        func centered(_ text: String) -> Bool {
            let position = ns.range(of: text).location
            return doc.styles.contains { $0.kind == "centered" && $0.offset <= position && position < $0.offset + $0.length }
        }
        XCTAssertTrue(centered("独立居中"))
        XCTAssertTrue(centered("继承居中"))
        XCTAssertFalse(centered("左对齐正文"))
        XCTAssertFalse(centered("普通正文"))
    }

    func testLiteralEscapedEntitiesAreDecodedOnlyOnce() throws {
        let doc = try document("<p>显示实体 &amp;lt;tag&amp;gt; 与 &lt;tag&gt;。</p>")
        XCTAssertTrue(doc.text.contains("&lt;tag&gt; 与 <tag>"))
    }

    func testHiddenNestedElementsDoNotLeakOrEatFollowingText() throws {
        let doc = try document("<p>可见甲</p><div hidden='hidden'><div>隐藏甲</div>隐藏乙</div><p>可见乙</p><p style='display:none'>隐藏丙</p><p>可见丙</p><script>const text = '<span>'; if (a < b) call();</script><p>脚本后正文</p>")
        XCTAssertFalse(doc.text.contains("隐藏"))
        for text in ["可见甲", "可见乙", "可见丙", "脚本后正文"] { XCTAssertTrue(doc.text.contains(text)) }
    }

    @MainActor
    func testUnifiedLayoutRenderingAndContinuousAlignment() throws {
        let doc = try document("<p style='text-align:center'>统一阅读排版示例</p><p>正文使用统一字体与段落间距。English 与中文混排，保留完整文字。</p><figure><figcaption>图注：图中的说明文字不再丢失。</figcaption></figure><table><tr><th>名称</th><th>数值</th></tr><tr><td>项目甲</td><td>12</td></tr></table><dl><dt>术语</dt><dd>释义独立成段，避免粘连。</dd></dl><p>转义示例：&amp;lt;tag&amp;gt; 与 &lt;tag&gt;。</p>")
        let continuous = ReaderContinuousTextLayout.make(text: doc.text, size: 21, isDark: false,
            publisherLayout: true, headings: doc.headings, styles: doc.styles)
        XCTAssertEqual((continuous.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.alignment, .center)
        for dark in [false, true] {
            let result = ReaderPaginator.paginate(text: doc.text, size: 21, width: 330, height: 580, dark: dark,
                structuredHeadings: doc.headings, styledRanges: doc.styles, sectionBreaks: doc.pageBreaks, publisherLayout: true)
            XCTAssertEqual(result.pages.map(\.plainText).joined(), doc.text)
            let page = try XCTUnwrap(result.pages.first)
            let canvas = ReaderPageCanvas(frame: CGRect(x: 0, y: 0, width: 330, height: 580))
            canvas.backgroundColor = dark ? .black : .white
            canvas.page = page.attributedText
            let image = UIGraphicsImageRenderer(size: canvas.bounds.size).image { context in
                canvas.layer.render(in: context.cgContext)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = dark ? "统一排版-深色" : "统一排版-浅色"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testPaginationMatrixPreservesAllUTF16AndStyles() throws {
        let body = (0..<100).map { "<p>第\($0)段：中文，English words，繁體字，😀家庭👨‍👩‍👧‍👦，é。不可丢字。</p>" }.joined()
        let doc = try document("<h1>第一章</h1>" + body)
        for size: CGFloat in [16, 21, 30] {
            for width: CGFloat in [280, 350, 700] {
                let result = ReaderPaginator.paginate(text: doc.text, size: size, width: width, height: 500, dark: false,
                    structuredHeadings: doc.headings, styledRanges: doc.styles, sectionBreaks: doc.pageBreaks, publisherLayout: true)
                XCTAssertEqual(result.pages.map(\.plainText).joined(), doc.text)
                var expected = 0
                for page in result.pages {
                    XCTAssertEqual(page.offset, expected)
                    XCTAssertFalse(page.plainText.contains("�"))
                    expected += (page.plainText as NSString).length
                }
                XCTAssertEqual(expected, (doc.text as NSString).length)
            }
        }
    }
}
