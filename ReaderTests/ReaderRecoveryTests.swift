import Foundation
import Testing
@testable import Reader

@Suite("书库保护和编码测试", .serialized)
struct ReaderRecoveryTests {
    private struct Fixture: LibraryBookRecord, Equatable {
        let id: UUID
        let fileName: String
    }

    @Test func damagedIndexIsPreservedAndRebuilt() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let id = UUID()
        let source = directory.appendingPathComponent("\(id.uuidString).txt")
        try "真实书籍内容".write(to: source, atomically: true, encoding: .utf8)
        let original = Data("{index broken".utf8)
        try original.write(to: directory.appendingPathComponent("books.json"))
        let outcome: LibraryRecoveryManager.LoadResult<Fixture> = try LibraryRecoveryManager.loadOrRecover(
            directory: directory, recoverItem: { Fixture(id: $1, fileName: $0.lastPathComponent) })
        #expect(outcome.books.count == 1)
        #expect(outcome.books.first?.id == id)
        #expect(outcome.message != nil)
        let recovery = directory.appendingPathComponent("ReaderRecovery")
        let stored = try fm.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)
        #expect(stored.contains(where: { (try? Data(contentsOf: $0)) == original }))
        let rebuilt = try JSONDecoder().decode([Fixture].self,
            from: Data(contentsOf: directory.appendingPathComponent("books.json")))
        #expect(rebuilt.count == 1)
    }

    @Test func deletionCanBeRestored() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let id = UUID()
        let book = Fixture(id: id, fileName: "\(id.uuidString).txt")
        let path = directory.appendingPathComponent(book.fileName)
        try "书籍内容".write(to: path, atomically: true, encoding: .utf8)
        let entry = try LibraryRecoveryManager.moveToTrash(book: book, id: id, assets: [path], directory: directory)
        #expect(!fm.fileExists(atPath: path.path))
        #expect(LibraryRecoveryManager.trashEntries(in: directory, as: Fixture.self).count == 1)
        try LibraryRecoveryManager.restore(entry, in: directory)
        #expect(fm.fileExists(atPath: path.path))
        #expect(LibraryRecoveryManager.trashEntries(in: directory, as: Fixture.self).isEmpty)
    }

    @Test func utf8AndUtf16BOM() throws {
        #expect(try TextEncodingDetector.decode(Data("简体中文".utf8)).text == "简体中文")
        let utf16 = Data([0xFF, 0xFE, 0x2D, 0x4E, 0x87, 0x65])
        #expect(try TextEncodingDetector.decode(utf16).text == "中文")
        let noBOM = Data([0x48, 0x00, 0x65, 0x00, 0x6C, 0x00, 0x6C, 0x00, 0x6F, 0x00])
        #expect(try TextEncodingDetector.decode(noBOM).text == "Hello")
        let big5 = Data([0xC1, 0x63, 0xC5, 0xE9, 0xA4, 0xA4, 0xA4, 0xE5])
        #expect(try TextEncodingDetector.decode(big5).text == "繁體中文")
    }

    @Test func epubBudgetRejectsExcessText() throws {
        var limits = EPUBResourceBudget.Limits()
        limits.maximumTextUTF16Units = 3
        let budget = EPUBResourceBudget(limits: limits)
        try budget.appendText(units: 3)
        #expect(throws: EPUBResourceBudget.BudgetError.self) {
            try budget.appendText(units: 1)
        }
    }

}
