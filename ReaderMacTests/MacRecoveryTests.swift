import Foundation
import XCTest
@testable import ReaderMac

final class MacRecoveryTests: XCTestCase {
    private struct Fixture: LibraryBookRecord {
        let id: UUID
        let fileName: String
    }

    func testRecoveryKeepsCorruptedBytes() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let id = UUID()
        try Data("test".utf8).write(to: folder.appendingPathComponent("\(id.uuidString).epub"))
        let damaged = Data("not json".utf8)
        try damaged.write(to: folder.appendingPathComponent("books.json"))
        let loaded: LibraryRecoveryManager.LoadResult<Fixture> = try LibraryRecoveryManager.loadOrRecover(
            directory: folder, recoverItem: { Fixture(id: $1, fileName: $0.lastPathComponent) })
        XCTAssertEqual(loaded.books.count, 1)
        let recovery = folder.appendingPathComponent("ReaderRecovery")
        let entries = try fm.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)
        XCTAssertTrue(entries.contains { (try? Data(contentsOf: $0)) == damaged })
    }

    func testTrashRestoreAndEncoding() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let id = UUID()
        let original = folder.appendingPathComponent("\(id.uuidString).txt")
        try Data("hello".utf8).write(to: original)
        let entry = try LibraryRecoveryManager.moveToTrash(
            book: Fixture(id: id, fileName: original.lastPathComponent), id: id,
            assets: [original], directory: folder)
        XCTAssertFalse(fm.fileExists(atPath: original.path))
        try LibraryRecoveryManager.restore(entry, in: folder)
        XCTAssertTrue(fm.fileExists(atPath: original.path))
        XCTAssertEqual(try TextEncodingDetector.decode(Data("测试".utf8)).text, "测试")
        let big5 = Data([0xC1, 0x63, 0xC5, 0xE9, 0xA4, 0xA4, 0xA4, 0xE5])
        XCTAssertEqual(try TextEncodingDetector.decode(big5).text, "繁體中文")
    }

    func testEPUBResourceBudgetExcessText() throws {
        var limits = EPUBResourceBudget.Limits()
        limits.maximumTextUTF16Units = 8
        let budget = EPUBResourceBudget(limits: limits)
        try budget.appendText(units: 8)
        XCTAssertThrowsError(try budget.appendText(units: 1))
    }

}
