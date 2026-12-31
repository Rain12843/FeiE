import XCTest
@testable import ReaderMac

final class MacPublisherChapterPerformanceTests: XCTestCase {
    func testLongSpineNavigationLookupDoesNotBlockMainThread() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // A full long spine; archive preparation is outside the lookup measurement.
        let count = 2000
        let manifest = (0..<count).map { "<item id='c\($0)' href='c\($0).html'/>" }.joined()
        let spine = (0..<count).map { "<itemref idref='c\($0)'/>" }.joined()
        try Data("<package><manifest>\(manifest)</manifest><spine>\(spine)</spine></package>".utf8)
            .write(to: root.appendingPathComponent("book.opf"))
        for i in 0..<count {
            try Data("<html><head></head><body><p>第\(i)章正文。</p></body></html>".utf8)
                .write(to: root.appendingPathComponent("c\(i).html"))
        }
        let source = root.appendingPathComponent("book.epub")
        let zip = Process(); zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = root; zip.arguments = ["-q", source.path, "book.opf"] + (0..<count).map { "c\($0).html" }
        try zip.run(); zip.waitUntilExit(); XCTAssertEqual(zip.terminationStatus, 0)
        let document = try MacEPUBFastParser.readDocument(resources: MacEPUBResources.acquire(source))
        let mapper = ReaderEPUBLocatorMapper(document: document, digest: "chapter-performance")
        let package = try PublisherEPUBPackage.prepare(source)
        let last = try XCTUnwrap(document.spineRanges.last)
        var locator = mapper.locator(at: last.startUTF16)
        locator.spineIndex = 0 // href wins over a stale positional hint.
        let started = ProcessInfo.processInfo.systemUptime
        for _ in 0..<100 { XCTAssertEqual(package.chapterIndex(for: locator), count - 1) }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        print("[ChapterLookup] 2000 chapters, 100 updates seconds=\(elapsed)")
        XCTAssertLessThan(elapsed, 0.2, "Repeated reading updates must leave the main thread available for directory clicks")
        XCTAssertEqual(package.href(for: package.spine[count - 1]), "c1999.html")
        XCTAssertNil(package.chapterIndex(forHref: "outside.html"))
        locator.spineHref = "C1999.HTML"
        XCTAssertEqual(package.chapterIndex(for: locator), count - 1)
        locator.spineHref = "missing.html"; locator.spineIndex = count + 10
        XCTAssertEqual(package.chapterIndex(for: locator), count - 1)
    }
}
