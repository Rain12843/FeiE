import XCTest
import ZIPFoundation
@testable import ReaderMac

final class EPUBValidationTests: XCTestCase {
    private func fixture(extra: [(String, Entry.EntryType)] = [], corrupt: Bool = false, corruptContainer: Bool = false, oversized: Bool = false, uppercaseReferences: Bool = false) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        do {
            let archive = try Archive(url: url, accessMode: .create)
            let files = [
                ("META-INF/container.xml", "<container><rootfiles><rootfile full-path=\"book.opf\"/></rootfiles></container>"),
                ("book.opf", "<package><metadata><creator>AUTHOR_SENTINEL</creator></metadata><manifest><item id=\"c\" href=\"chapter.xhtml\" media-type=\"application/xhtml+xml\"/></manifest><spine><itemref idref=\"c\"/></spine></package>"),
                ("chapter.xhtml", "<html><head></head><body><p>正文测试。</p></body></html>")]
            for (path, text) in files {
                let content = uppercaseReferences ? text.replacingOccurrences(of: "book.opf", with: "BOOK.OPF").replacingOccurrences(of: "chapter.xhtml", with: "CHAPTER.XHTML") : text
                let data = Data(content.utf8)
                try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { offset, size in
                    data.subdata(in: Int(offset)..<(Int(offset) + size))
                }
            }
            if oversized {
                try archive.addEntry(with: "unused.bin", type: .file, uncompressedSize: Int64(26_214_400)) { _, size in
                    Data(repeating: 0, count: size)
                }
            }
            for (path, type) in extra {
                let data = Data("payload".utf8)
                try archive.addEntry(with: path, type: type, uncompressedSize: Int64(data.count)) { offset, size in
                    data.subdata(in: Int(offset)..<(Int(offset) + size))
                }
            }
        }
        if corrupt || corruptContainer {
            var bytes = try Data(contentsOf: url)
            let range = try XCTUnwrap(bytes.range(of: Data((corruptContainer ? "<container>" : "AUTHOR_SENTINEL").utf8)))
            bytes[range.lowerBound] = UInt8(ascii: "X")
            try bytes.write(to: url)
        }
        return url
    }

    private func rejected(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try EPUBParser.readDocument(from: url), file: file, line: line)
        #if os(macOS)
        XCTAssertThrowsError(try MacEPUBFastParser.readDocument(from: url), file: file, line: line)
        XCTAssertThrowsError(try PublisherEPUBPackage.prepare(url), file: file, line: line)
        #else
        XCTAssertNil(BookMetadataExtractor.read(url: url, type: "epub").author, file: file, line: line)
        #endif
    }

    func testTraversalEntryRejectedAcrossEntries() throws {
        rejected(try fixture(extra: [("../escape", .file)]))
    }
    func testCaseCollisionRejectedAcrossEntries() throws {
        rejected(try fixture(extra: [("CHAPTER.XHTML", .file)]))
    }
    func testSymlinkRejectedAcrossEntries() throws {
        rejected(try fixture(extra: [("link", .symlink)]))
    }
    func testCorruptCRCRejectedAcrossEntries() throws {
        rejected(try fixture(corrupt: true))
    }
    func testValidBookAcceptedAcrossEntries() throws {
        let url = try fixture()
        XCTAssertTrue(try EPUBParser.readDocument(from: url).text.contains("正文测试"))
        #if os(macOS)
        XCTAssertTrue(try MacEPUBFastParser.readDocument(from: url).text.contains("正文测试"))
        XCTAssertEqual(try PublisherEPUBPackage.prepare(url).spine.count, 1)
        #else
        XCTAssertEqual(BookMetadataExtractor.read(url: url, type: "epub").author, "AUTHOR_SENTINEL")
        #endif
    }
    func testReferenceRulesKeepInternalParentsAndRejectEscapes() {
        XCTAssertEqual(EPUBResourceBudget.resourcePath("../Text/ch%201.xhtml?x=1#top", relativeTo: "OPS/Nav"), "OPS/Text/ch 1.xhtml")
        for href in ["../../escape", "/chapter.xhtml", "file:chapter.xhtml", "%2e%2e/escape", "bad%00name", "bad\\name"] {
            XCTAssertNil(EPUBResourceBudget.resourcePath(href))
        }
    }
    func testCorruptContainerDoesNotFallBackPastValidation() throws {
        rejected(try fixture(corruptContainer: true))
    }
    func testOversizedUnusedEntryIsRejectedByAllConsumers() throws {
        rejected(try fixture(oversized: true))
    }
    func testCaseInsensitiveReferencesRemainCompatible() throws {
        let url = try fixture(uppercaseReferences: true)
        XCTAssertTrue(try EPUBParser.readDocument(from: url).text.contains("正文测试"))
        #if os(macOS)
        XCTAssertTrue(try MacEPUBFastParser.readDocument(from: url).text.contains("正文测试"))
        XCTAssertEqual(try PublisherEPUBPackage.prepare(url).spine.count, 1)
        #else
        XCTAssertEqual(BookMetadataExtractor.read(url: url, type: "epub").author, "AUTHOR_SENTINEL")
        #endif
    }
}
