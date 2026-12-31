import XCTest
import SwiftUI
import PDFKit
@testable import ReaderMac

@MainActor final class MacPDFPositionTests: XCTestCase {
    private func fixture(at root: URL, pages: Int = 3) throws -> URL {
        let document = PDFDocument()
        for i in 0..<pages {
            let image = NSImage(size: NSSize(width: 400, height: 600))
            image.lockFocus()
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 400, height: 600).fill()
            NSString(string: "Page \(i + 1)").draw(at: NSPoint(x: 40, y: 400), withAttributes: nil)
            image.unlockFocus()
            document.insert(try XCTUnwrap(PDFPage(image: image)), at: i)
        }
        let url = root.appendingPathComponent(UUID().uuidString + ".pdf")
        XCTAssertTrue(document.write(to: url))
        return url
    }

    private func pdf(in view: NSView) -> PDFView? {
        if let pdf = view as? PDFView { return pdf }
        return view.subviews.compactMap { pdf(in: $0) }.first
    }

    private func host(book: MacBook, url: URL) -> NSHostingView<MacReaderView> {
        let host = NSHostingView(rootView: MacReaderView(book: book, url: url))
        host.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        host.layoutSubtreeIfNeeded()
        return host
    }

    func testReopeningPDFRestoresLastPage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try fixture(at: root)
        let book = MacBook(id: UUID(), title: "PDF", fileName: url.lastPathComponent, addedAt: Date())
        defer { UserDefaults.standard.removeObject(forKey: "ReaderMac.pdf.page.\(book.id.uuidString)") }
        var first: NSHostingView<MacReaderView>? = host(book: book, url: url)
        try await Task.sleep(for: .milliseconds(200))
        let view = try XCTUnwrap(pdf(in: first!))
        view.go(to: try XCTUnwrap(view.document?.page(at: 2)))
        XCTAssertEqual(view.document?.index(for: try XCTUnwrap(view.currentPage)), 2)
        first = nil
        let reopened = host(book: book, url: url)
        try await Task.sleep(for: .milliseconds(200))
        let restored = try XCTUnwrap(pdf(in: reopened))
        XCTAssertEqual(restored.document?.index(for: try XCTUnwrap(restored.currentPage)), 2)
    }

    func testSwitchingBooksKeepsIndependentPositionsAndDoesNotResetOnUpdate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try fixture(at: root), b = try fixture(at: root)
        let first = MacBook(id: UUID(), title: "A", fileName: a.lastPathComponent, addedAt: Date())
        let second = MacBook(id: UUID(), title: "B", fileName: b.lastPathComponent, addedAt: Date())
        let keyA = "ReaderMac.pdf.page.\(first.id.uuidString)"
        let keyB = "ReaderMac.pdf.page.\(second.id.uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: keyA); UserDefaults.standard.removeObject(forKey: keyB) }
        UserDefaults.standard.set(2, forKey: keyA)
        UserDefaults.standard.set(1, forKey: keyB)
        let reader = host(book: first, url: a)
        try await Task.sleep(for: .milliseconds(150))
        var view = try XCTUnwrap(pdf(in: reader))
        XCTAssertEqual(view.document?.index(for: try XCTUnwrap(view.currentPage)), 2)
        reader.rootView = MacReaderView(book: second, url: b)
        reader.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        view = try XCTUnwrap(pdf(in: reader))
        XCTAssertEqual(view.document?.index(for: try XCTUnwrap(view.currentPage)), 1)
        view.go(to: try XCTUnwrap(view.document?.page(at: 0)))
        reader.rootView = MacReaderView(book: second, url: b)
        reader.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(view.document?.index(for: try XCTUnwrap(view.currentPage)), 0)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: keyA), 2)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: keyB), 0)
        reader.rootView = MacReaderView(book: first, url: a)
        reader.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        view = try XCTUnwrap(pdf(in: reader))
        XCTAssertEqual(view.document?.index(for: try XCTUnwrap(view.currentPage)), 2)
    }

    func testSavedPageIsClampedAndLoadingDoesNotOverwriteIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try fixture(at: root)
        for saved in [-5, 500] {
            let book = MacBook(id: UUID(), title: "PDF", fileName: url.lastPathComponent, addedAt: Date())
            let key = "ReaderMac.pdf.page.\(book.id.uuidString)"
            defer { UserDefaults.standard.removeObject(forKey: key) }
            UserDefaults.standard.set(saved, forKey: key)
            let reader = host(book: book, url: url)
            try await Task.sleep(for: .milliseconds(150))
            let view = try XCTUnwrap(pdf(in: reader))
            let expected = saved < 0 ? 0 : 2
            XCTAssertEqual(view.document?.index(for: try XCTUnwrap(view.currentPage)), expected)
            XCTAssertEqual(UserDefaults.standard.integer(forKey: key), expected)
        }
    }
    func testStressRapidBookSwitchResizeAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = try (0..<3).map { _ in try fixture(at: root, pages: 12) }
        let books = urls.enumerated().map { MacBook(id: UUID(), title: "Stress \($0.offset)", fileName: $0.element.lastPathComponent, addedAt: Date()) }
        defer { for book in books { UserDefaults.standard.removeObject(forKey: "ReaderMac.pdf.page.\(book.id.uuidString)") } }
        var expected = [0, 0, 0]
        let reader = host(book: books[0], url: urls[0])
        for iteration in 0..<60 {
            let index = iteration % books.count
            reader.rootView = MacReaderView(book: books[index], url: urls[index])
            reader.frame.size = NSSize(width: iteration % 2 == 0 ? 700 : 1000, height: 500)
            reader.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            let view = try XCTUnwrap(pdf(in: reader))
            XCTAssertEqual(view.document?.index(for: try XCTUnwrap(view.currentPage)), expected[index], "切书恢复 iteration=\(iteration)")
            let target = (iteration * 7) % 12
            view.go(to: try XCTUnwrap(view.document?.page(at: target)))
            expected[index] = target
            XCTAssertEqual(UserDefaults.standard.integer(forKey: "ReaderMac.pdf.page.\(books[index].id.uuidString)"), target)
        }
        for index in books.indices {
            let reopened = host(book: books[index], url: urls[index])
            try await Task.sleep(for: .milliseconds(100))
            let view = try XCTUnwrap(pdf(in: reopened))
            XCTAssertEqual(view.document?.index(for: try XCTUnwrap(view.currentPage)), expected[index])
        }
    }

}
