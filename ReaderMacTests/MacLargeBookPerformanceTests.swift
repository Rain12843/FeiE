import XCTest
import CryptoKit
@testable import ReaderMac

final class MacLargeBookPerformanceTests: XCTestCase {
    func testLargeBookPreparationPreservesCompleteSpine() throws {
        guard let directory = ProcessInfo.processInfo.environment["READER_EPUB_FIXTURES"] else { throw XCTSkip("请设置 READER_EPUB_FIXTURES") }
        let source = URL(fileURLWithPath: directory).appendingPathComponent("栩栩若生.epub")
        guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("Local large book unavailable") }
        let start = Date()
        let resources = try MacEPUBResources.acquire(source)
        let acquired = Date()
        let document = try MacEPUBFastParser.readDocument(resources: resources)
        let parsed = Date()
        let package = try PublisherEPUBPackage.prepare(source)
        let prepared = Date()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let digest = SHA256.hash(data: try encoder.encode(document)).map { String(format: "%02x", $0) }.joined()
        print("[LargeBook] documentSHA256=\(digest)")
        XCTAssertLessThan(parsed.timeIntervalSince(acquired), 9, "Large-book parsing should stay within the opening-time budget")
        XCTAssertGreaterThan(package.spine.count, 800)
        XCTAssertFalse(document.text.isEmpty)
        XCTAssertTrue(package.resources === resources)
        print(String(format: "[LargeBook] acquire=%.3f parse=%.3f publisher=%.3f total=%.3f", acquired.timeIntervalSince(start), parsed.timeIntervalSince(acquired), prepared.timeIntervalSince(parsed), prepared.timeIntervalSince(start)))
    }
}
