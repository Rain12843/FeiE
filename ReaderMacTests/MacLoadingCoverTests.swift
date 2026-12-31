import XCTest
import ImageIO
@testable import ReaderMac

final class MacLoadingCoverTests: XCTestCase {
    func testRealBookCoverLoadsBeforeFullTextAndIsBounded() throws {
        guard let directory = ProcessInfo.processInfo.environment["READER_EPUB_FIXTURES"] else { throw XCTSkip("请设置 READER_EPUB_FIXTURES") }
        let source = URL(fileURLWithPath: directory).appendingPathComponent("栩栩若生.epub")
        guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("Local EPUB unavailable") }
        let resources = try MacEPUBResources.acquire(source)
        let start = Date()
        let bytes = try XCTUnwrap(MacEPUBCover.read(resources: resources))
        print("[LoadingCover] seconds=\(Date().timeIntervalSince(start)), entries=\(resources.extractionCount)")
        XCTAssertLessThan(resources.extractionCount, 10)
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        XCTAssertLessThanOrEqual(max(image.width, image.height), 600)
        XCTAssertGreaterThan(min(image.width, image.height), 0)
    }
}
