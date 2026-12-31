import XCTest
@testable import ReaderMac

final class MacEPUBResourceTests: XCTestCase {
    private func fixture(encoding: String.Encoding = .utf8) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
        let container = "<container><rootfiles><rootfile full-path=\"book.opf\"/></rootfiles></container>"
        let opf = "<package><manifest><item id=\"c\" href=\"chapter.xhtml\" media-type=\"application/xhtml+xml\"/></manifest><spine><itemref idref=\"c\"/></spine></package>"
        let html = "<html><head><meta charset=\"utf-16\"/><title>测试</title></head><body><h1>第一章</h1><p>正文甲乙🙂。</p></body></html>"
        try Data(container.utf8).write(to: dir.appendingPathComponent("META-INF/container.xml"))
        try Data(opf.utf8).write(to: dir.appendingPathComponent("book.opf"))
        try XCTUnwrap(html.data(using: encoding)).write(to: dir.appendingPathComponent("chapter.xhtml"))
        let url = dir.appendingPathComponent("book.epub")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = dir
        zip.arguments = ["-q", url.path, "META-INF/container.xml", "book.opf", "chapter.xhtml"]
        try zip.run(); zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return url
    }

    func testParserAndPublisherShareExtractionAndFinalOwnerCleansUp() throws {
        let url = try fixture()
        var resource: MacEPUBResources? = try .acquire(url)
        let root = try XCTUnwrap(resource).root
        weak var weakResource = resource
        let document = try MacEPUBFastParser.readDocument(resources: XCTUnwrap(resource))
        XCTAssertTrue(document.text.contains("正文甲乙"))
        let count = try XCTUnwrap(resource).extractionCount
        var first: PublisherEPUBPackage? = try .prepare(url)
        var second: PublisherEPUBPackage? = try .prepare(url)
        XCTAssertTrue(first?.resources === resource)
        XCTAssertEqual(first?.root, second?.root)
        XCTAssertEqual(resource?.extractionCount, count)
        let raw = try XCTUnwrap(resource?.data("chapter.xhtml"))
        XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains("Content-Security-Policy"))
        let html = try String(contentsOf: XCTUnwrap(first?.spine.first), encoding: .utf8)
        XCTAssertTrue(html.contains("Content-Security-Policy"))
        resource = nil; first = nil
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
        XCTAssertNotNil(second)
        second = nil
        XCTAssertNil(weakResource)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testConcurrentAcquireSharesResource() throws {
        let url = try fixture()
        let resource = try MacEPUBResources.acquire(url)
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            do {
                let other = try MacEPUBResources.acquire(url)
                XCTAssertTrue(resource === other)
                XCTAssertNotNil(try other.data("chapter.xhtml"))
            } catch { XCTFail("\(error)") }
        }
        XCTAssertEqual(resource.extractionCount, 1)
    }

    func testFailedRenderCanRetryWithoutDeletingLiveRawFiles() throws {
        let url = try fixture()
        let resource = try MacEPUBResources.acquire(url)
        enum Failure: Error { case expected }
        XCTAssertThrowsError(try resource.publisherRoot { _ in throw Failure.expected })
        XCTAssertFalse(FileManager.default.fileExists(atPath: resource.root.appendingPathComponent("render").path))
        XCTAssertNotNil(try resource.data("chapter.xhtml"))
        let pack = try PublisherEPUBPackage.prepare(url)
        XCTAssertTrue(pack.resources === resource)
        XCTAssertEqual(resource.extractionCount, 3)
    }
    func testAbandonedSweepKeepsActiveLease() throws {
        let resource = try MacEPUBResources.acquire(fixture())
        let future = Date().addingTimeInterval(172_800)
        MacEPUBResources.cleanupAbandoned(in: resource.root.deletingLastPathComponent(), now: future)
        XCTAssertTrue(FileManager.default.fileExists(atPath: resource.root.path))
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let abandoned = base.appendingPathComponent("ReaderMacEPUB-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        MacEPUBResources.cleanupAbandoned(in: base, now: future)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
    }
    func testSourceChangeDoesNotReuseOldResource() throws {
        let url = try fixture()
        let first = try MacEPUBResources.acquire(url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: url.path)
        let second = try MacEPUBResources.acquire(url)
        XCTAssertFalse(first === second)
        XCTAssertNotEqual(first.root, second.root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.root.path))
    }
    func testPublisherNormalizesDecodedHTMLCharset() throws {
        let pack = try PublisherEPUBPackage.prepare(fixture(encoding: .utf16))
        let html = try String(contentsOf: XCTUnwrap(pack.spine.first), encoding: .utf8)
        XCTAssertTrue(html.contains("正文甲乙🙂。"))
        XCTAssertTrue(html.contains("charset=\"utf-8\""))
        XCTAssertFalse(html.contains("charset=\"utf-16\""))
    }
}
