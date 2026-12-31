import XCTest
@testable import ReaderMac

@MainActor final class MacOperationResultTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testRepeatedResultGetsFullThreeSeconds() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MacBookStore(directory: root)
        store.showResult("已恢复")
        let firstID = store.operationResult?.id
        try await Task.sleep(for: .seconds(2))
        store.showResult("已恢复")
        XCTAssertNotEqual(firstID, store.operationResult?.id)
        try await Task.sleep(for: .seconds(1.2))
        XCTAssertNotNil(store.operationResult, "旧计时器不能清除新提示")
        try await Task.sleep(for: .seconds(2))
        XCTAssertNil(store.operationResult)
    }

    func testImportMixedResultsAndPermanentDeletion() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try Data("第一章 测试\n这是测试正文。".utf8).write(to: source)
        let store = MacBookStore(directory: root.appendingPathComponent("library"))
        store.importBooks(from: [source, source, root.appendingPathComponent("missing.txt")])
        for _ in 0..<200 {
            if !store.isImporting { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(store.isImporting)
        XCTAssertTrue(store.operationResult?.message.contains("成功导入 1 本，重复 1 本，失败 1 本") == true)
        XCTAssertTrue(store.operationResult?.isError == true)
        let book = try XCTUnwrap(store.books.first)
        store.remove(book)
        XCTAssertTrue(store.books.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url(for: book).path))
        let reopened = MacBookStore(directory: root.appendingPathComponent("library"))
        XCTAssertTrue(reopened.books.isEmpty)
        XCTAssertTrue(LibraryRecoveryManager.trashEntries(in: root.appendingPathComponent("library"), as: MacBook.self).isEmpty)
        XCTAssertTrue(store.operationResult?.message.contains("已永久删除") == true)
        XCTAssertFalse(try XCTUnwrap(store.operationResult).isError)
    }
}
