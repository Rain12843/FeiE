import XCTest
import ZIPFoundation
@testable import ReaderMac

final class MacParserNormalizationTests: XCTestCase {
    func testManyChaptersKeepWhitespaceEntitiesAndLinkOffsets() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        defer { try? FileManager.default.removeItem(at: url) }
        let count = 300
        do {
            let archive = try Archive(url: url, accessMode: .create)
            func add(_ path: String, _ text: String) throws {
                let bytes = Data(text.utf8)
                try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count)) { offset, size in
                    bytes.subdata(in: Int(offset)..<(Int(offset) + size))
                }
            }
            let manifest = (0..<count).map { "<item id='c\($0)' href='c\($0).html' media-type='application/xhtml+xml'/>" }.joined()
            let spine = (0..<count).map { "<itemref idref='c\($0)'/>" }.joined()
            try add("book.opf", "<package><manifest>\(manifest)</manifest><spine>\(spine)</spine></package>")
            for i in 0..<count {
                try add("c\(i).html", "<html><BODY><h2 id='title'>chapter \(i)</h2><p>甲\t\n &amp;\u{2003}乙 😀</p><p><a href='c0.html#title'>返回</a></p></BODY></html>")
            }
        }
        let doc = try MacEPUBFastParser.readDocument(from: url)
        let expected = (0..<count).map { "chapter \($0)\n甲 & 乙 😀\n返回" }.joined(separator: "\n")
        XCTAssertEqual(doc.text, expected)
        XCTAssertEqual(doc.spineRanges.count, count)
        XCTAssertEqual(doc.headings.count, count)
        let text = doc.text as NSString
        for (i, chapter) in doc.spineRanges.enumerated() {
            XCTAssertEqual(text.substring(with: NSRange(location: chapter.startUTF16, length: chapter.lengthUTF16)), "chapter \(i)\n甲 & 乙 😀\n返回")
            XCTAssertEqual(doc.headings[i].offset, chapter.startUTF16)
        }
        let links = doc.styles.filter { $0.kind == "link" }
        XCTAssertEqual(links.count, count)
        XCTAssertTrue(links.allSatisfy { $0.destination == 0 })
    }
}
