import XCTest
import ZIPFoundation
import CoreFoundation
@testable import ReaderMac

final class MacEPUBUnifiedLayoutTests: XCTestCase {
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

    func testRealBookCorpusHasValidTextAndRanges() throws {
        guard let directory = ProcessInfo.processInfo.environment["READER_EPUB_FIXTURES"] else { throw XCTSkip("请设置 READER_EPUB_FIXTURES") }
        let folder = URL(fileURLWithPath: directory)
        let names = ["How To Win Friends and Influence People .epub", "唐诗里的烟火人间.epub", "一看就懂的史记.epub", "苏菲的世界.epub", "栩栩若生.epub", "霍乱时期的爱情.epub"]
        guard FileManager.default.fileExists(atPath: folder.path) else { throw XCTSkip("本地书籍样本不可用") }
        for name in names {
            let doc = try EPUBParser.readDocument(from: folder.appendingPathComponent(name))
            let length = (doc.text as NSString).length
            XCTAssertGreaterThan(length, 100, name)
            XCTAssertFalse(doc.spineRanges.isEmpty, name)
            for style in doc.styles {
                XCTAssertGreaterThanOrEqual(style.offset, 0, name)
                XCTAssertLessThanOrEqual(style.offset + style.length, length, name)
            }
            for chapter in doc.spineRanges {
                XCTAssertLessThanOrEqual(chapter.startUTF16 + chapter.lengthUTF16, length, name)
            }
            print("[EPUB-Corpus] \(name) utf16=\(length) spine=\(doc.spineRanges.count)")
        }
    }
}
