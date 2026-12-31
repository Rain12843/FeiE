import XCTest
@testable import ReaderMac

@MainActor final class MacRecentReadingTests: XCTestCase {
    func testRecentReadingPersistsAfterDeletion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let older = MacBook(id: UUID(), title: "较早导入", fileName: "older.txt", addedAt: Date(timeIntervalSince1970: 10))
        let newer = MacBook(id: UUID(), title: "较新导入", fileName: "newer.txt", addedAt: Date(timeIntervalSince1970: 20))
        for book in [older, newer] {
            try Data("测试正文".utf8).write(to: root.appendingPathComponent(book.fileName))
        }
        try JSONEncoder().encode([older, newer]).write(to: root.appendingPathComponent("books.json"))
        let store = MacBookStore(directory: root)
        XCTAssertEqual(store.booksByRecentReading.map(\.id), [newer.id, older.id])
        store.markAsRead(older.id, at: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(store.booksByRecentReading.map(\.id), [older.id, newer.id])
        store.markAsRead(newer.id, at: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(store.booksByRecentReading.map(\.id), [newer.id, older.id])
        store.markAsRead(older.id, at: Date(timeIntervalSince1970: 300))
        let reopened = MacBookStore(directory: root)
        XCTAssertEqual(reopened.booksByRecentReading.map(\.id), [older.id, newer.id])
        reopened.remove(older)
        XCTAssertEqual(MacBookStore(directory: root).booksByRecentReading.map(\.id), [newer.id])
        let unknown = UUID()
        reopened.markAsRead(unknown)
        XCTAssertNil(reopened.lastReadDates[unknown])
    }
}
