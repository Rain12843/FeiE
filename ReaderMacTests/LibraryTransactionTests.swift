import Foundation
import XCTest
@testable import ReaderMac

final class LibraryTransactionTests: XCTestCase {
    private struct Book: LibraryBookRecord, Equatable { let id: UUID; let fileName: String }
    private enum Interruption: Error { case stopped }
    private func fixture() throws -> (URL, Book) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let book = Book(id: UUID(), fileName: "book.txt")
        try Data("original".utf8).write(to: root.appendingPathComponent(book.fileName))
        try JSONEncoder().encode([book]).write(to: root.appendingPathComponent("books.json"))
        return (root,book)
    }
    private func load(_ root: URL) throws -> LibraryRecoveryManager.LoadResult<Book> {
        try LibraryRecoveryManager.loadOrRecover(directory: root) { Book(id: $1, fileName: $0.lastPathComponent) }
    }
    func testDeleteAndRestoreSurviveEveryCommitBoundary() throws {
        for stage: LibraryRecoveryManager.Checkpoint in [.prepared, .moved(0), .indexCommitted] {
            let (root, book) = try fixture()
            defer { try? FileManager.default.removeItem(at: root) }
            XCTAssertThrowsError(try LibraryRecoveryManager.delete(book: book, id: book.id,
                assets: [root.appendingPathComponent(book.fileName)], replacing: [book], with: [], in: root) {
                    if $0 == stage { throw Interruption.stopped }
                })
            XCTAssertTrue(LibraryRecoveryManager.hasPendingOperation(in: root))
            XCTAssertThrowsError(try LibraryRecoveryManager.commitIndex([book], replacing: [book], in: root))
            XCTAssertEqual(try load(root).books, [])
            let entry = try XCTUnwrap(LibraryRecoveryManager.trashEntries(in: root, as: Book.self).first)
            XCTAssertThrowsError(try LibraryRecoveryManager.restore(entry, replacing: [], with: [book], in: root) {
                if $0 == stage { throw Interruption.stopped }
            })
            XCTAssertEqual(try load(root).books, [book])
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(book.fileName), encoding: .utf8), "original")
            XCTAssertFalse(LibraryRecoveryManager.hasPendingOperation(in: root))
            XCTAssertTrue(LibraryRecoveryManager.trashEntries(in: root, as: Book.self).isEmpty)
            XCTAssertEqual(try load(root).books, [book])
        }
    }
    func testPermanentDeletionSurvivesEveryBoundaryAndPreservesLegacyTrash() throws {
        for stage: LibraryRecoveryManager.Checkpoint in [.prepared, .moved(0), .indexCommitted, .filesRemoved] {
            let (root, book) = try fixture()
            defer { try? FileManager.default.removeItem(at: root) }
            let legacyFile = root.appendingPathComponent("legacy.txt")
            try Data("legacy".utf8).write(to: legacyFile)
            let legacy = Book(id: UUID(), fileName: "legacy.txt")
            let entry = try LibraryRecoveryManager.moveToTrash(book: legacy, id: legacy.id,
                assets: [legacyFile], directory: root)
            XCTAssertThrowsError(try LibraryRecoveryManager.delete(book: book, id: book.id,
                assets: [root.appendingPathComponent(book.fileName)], replacing: [book], with: [],
                in: root, permanently: true) {
                    if $0 == stage { throw Interruption.stopped }
                })
            XCTAssertEqual(try load(root).books, [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(book.fileName).path))
            XCTAssertEqual(LibraryRecoveryManager.trashEntries(in: root, as: Book.self).map(\.id), [entry.id])
            XCTAssertFalse(LibraryRecoveryManager.hasPendingOperation(in: root))
            XCTAssertEqual(try load(root).books, [])
        }
    }

    func testStaleSnapshotCannotMoveFilesOrOverwriteIndex() throws {
        let (root,book) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = Book(id: UUID(), fileName: "other.txt")
        try Data("other".utf8).write(to: root.appendingPathComponent(other.fileName))
        try LibraryRecoveryManager.commitIndex([book,other], replacing: [book], in: root)
        XCTAssertThrowsError(try LibraryRecoveryManager.delete(book: book, id: book.id,
            assets: [root.appendingPathComponent(book.fileName)], replacing: [book], with: [], in: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(book.fileName).path))
        XCTAssertEqual(try load(root).books, [book,other])
        XCTAssertFalse(LibraryRecoveryManager.hasPendingOperation(in: root))
    }
    func testLegacyMoveWithoutIndexCommitRestoresBookAndMetadata() throws {
        let (root, book) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try LibraryRecoveryManager.moveToTrash(book: book, id: book.id,
            assets: [root.appendingPathComponent(book.fileName)], directory: root)
        let result = try load(root)
        XCTAssertEqual(result.books, [book])
        XCTAssertNotNil(result.message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(book.fileName).path))
    }
    func testConflictingRecoveryPreservesBothOriginalsAndBlocksPurge() throws {
        let (root, book) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try LibraryRecoveryManager.delete(book: book, id: book.id,
            assets: [root.appendingPathComponent(book.fileName)], replacing: [book], with: [], in: root) {
                if $0 == .moved(0) { throw CocoaError(.fileWriteOutOfSpace) }
            })
        try Data("new content".utf8).write(to: root.appendingPathComponent(book.fileName))
        XCTAssertThrowsError(try load(root))
        let entry = try XCTUnwrap(LibraryRecoveryManager.trashEntries(in: root, as: Book.self).first)
        XCTAssertThrowsError(try LibraryRecoveryManager.permanentlyDelete(entry, in: root))
        XCTAssertTrue(LibraryRecoveryManager.hasPendingOperation(in: root))
        let trash = root.appendingPathComponent(".ReaderTrash").appendingPathComponent(entry.id.uuidString).appendingPathComponent(book.fileName)
        XCTAssertEqual(try String(contentsOf: trash, encoding: .utf8), "original")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(book.fileName), encoding: .utf8), "new content")
    }
    func testRecoveryDoesNotImportGeneratedTextCachesAsBooks() throws {
        let (root, book) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent(book.id.uuidString + ".cache.txt")
        try Data("parsed cache".utf8).write(to: cache)
        XCTAssertEqual(try load(root).books, [book])
        try FileManager.default.removeItem(at: root.appendingPathComponent("books.json"))
        XCTAssertEqual(try load(root).books.map(\.fileName), [book.fileName])
    }

}
