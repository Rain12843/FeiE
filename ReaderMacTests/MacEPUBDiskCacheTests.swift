import XCTest
@testable import ReaderMac

final class MacEPUBDiskCacheTests: XCTestCase {
    private func fixture() throws -> (URL, URL, MacEPUBFileStamp, MacEPUBDocumentBox) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("book.epub")
        try Data("source".utf8).write(to: source)
        let box = MacEPUBDocumentBox(document: .init(text: String(repeating: "正文", count: 150), headings: [], styles: [], pageBreaks: []))
        return (root, source, try MacEPUBFileStamp.read(source), box)
    }
    func testRoundTripAndLegacyCleanupPreservesLibrarySibling() async throws {
        let (root, source, stamp, box) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("Support/EPUBParsedCache")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("old snapshot".utf8).write(to: legacy.appendingPathComponent("old.plist"))
        let library = root.appendingPathComponent("Support/library.json")
        try Data("keep".utf8).write(to: library)
        let cache = MacEPUBDiskCache(directory: root.appendingPathComponent("Cache"), legacyDirectory: legacy)
        let token = await cache.revisionToken()
        await cache.write(box, source: source, stamp: stamp, revision: token)
        let restored = await cache.read(source: source, stamp: stamp)
        XCTAssertEqual(restored?.document.text, box.document.text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(try Data(contentsOf: library), Data("keep".utf8))
    }
    func testEveryWriteRespectsBudget() async throws {
        let (root, _, _, box) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Cache")
        let cache = MacEPUBDiskCache(directory: folder, maximumBytes: 2500)
        let token = await cache.revisionToken()
        for i in 0..<12 {
            let source = root.appendingPathComponent("book-\(i).epub")
            try Data("source".utf8).write(to: source)
            await cache.write(box, source: source, stamp: try MacEPUBFileStamp.read(source), revision: token)
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            let bytes = try files.reduce(0) { try $0 + $1.resourceValues(forKeys: [.fileSizeKey]).fileSize! }
            XCTAssertGreaterThan(bytes, 0)
            XCTAssertLessThanOrEqual(bytes, 2500)
        }
    }
    func testClearRejectsLateWritesAndAllowsNewGeneration() async throws {
        let (root, source, stamp, box) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MacEPUBDiskCache(directory: root.appendingPathComponent("Cache"))
        let old = await cache.revisionToken()
        await cache.remove(for: source)
        await cache.write(box, source: source, stamp: stamp, revision: old)
        let rejected = await cache.read(source: source, stamp: stamp)
        XCTAssertNil(rejected)
        let next = await cache.revisionToken()
        await cache.write(box, source: source, stamp: stamp, revision: next)
        let accepted = await cache.read(source: source, stamp: stamp)
        XCTAssertNotNil(accepted)
        await cache.removeAll()
        await cache.write(box, source: source, stamp: stamp, revision: next)
        let cleared = await cache.read(source: source, stamp: stamp)
        XCTAssertNil(cleared)
    }
    func testExpiredCorruptAndChangedSourcesMiss() async throws {
        let (root, source, stamp, box) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MacEPUBDiskCache(directory: root.appendingPathComponent("Cache"), lifetime: 60)
        let token = await cache.revisionToken()
        await cache.write(box, source: source, stamp: stamp, revision: token)
        let path = await cache.cacheURL(for: source)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -120)], ofItemAtPath: path.path)
        let expired = await cache.read(source: source, stamp: stamp)
        XCTAssertNil(expired)
        try Data("bad plist".utf8).write(to: path)
        let corrupt = await cache.read(source: source, stamp: stamp)
        XCTAssertNil(corrupt)
        try Data("changed source".utf8).write(to: source)
        await cache.write(box, source: source, stamp: stamp, revision: token)
        let stale = await cache.read(source: source, stamp: stamp)
        XCTAssertNil(stale)
    }
    func testOversizedSnapshotIsNotPersisted() async throws {
        let (root, source, stamp, box) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MacEPUBDiskCache(directory: root.appendingPathComponent("Cache"), maximumItemBytes: 16)
        let token = await cache.revisionToken()
        await cache.write(box, source: source, stamp: stamp, revision: token)
        let value = await cache.read(source: source, stamp: stamp)
        XCTAssertNil(value)
        let path = await cache.cacheURL(for: source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }

}
