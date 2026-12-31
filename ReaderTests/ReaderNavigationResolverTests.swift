import XCTest
@testable import Reader

final class ReaderNavigationResolverTests: XCTestCase {
    @MainActor
    func testFinalPageMarksBookFinishedWithoutMovingReadingAnchor() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "progress-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = BookStore(directory: directory, defaults: defaults)
        let book = BookItem(id: UUID(), title: "Test", fileName: "test.txt", createdAt: Date())
        let anchor = 200
        store.recordProgress(book, location: anchor, total: 400,
            atEnd: ReaderNavigationResolver.isCompletedPage(index: 2, count: 3, isPaginating: false))
        XCTAssertEqual(store.readingStatus(book).percent, 100)
        XCTAssertTrue(store.isReadFinished(book))
        store.recordProgress(book, location: 100, total: 400,
            atEnd: ReaderNavigationResolver.isCompletedPage(index: 1, count: 3, isPaginating: false))
        XCTAssertEqual(store.readingStatus(book).percent, 25)
        XCTAssertFalse(ReaderNavigationResolver.isCompletedPage(index: 0, count: 0, isPaginating: false))
        XCTAssertFalse(ReaderNavigationResolver.isCompletedPage(index: 2, count: 3, isPaginating: true))
        XCTAssertTrue(ReaderNavigationResolver.isCompletedPage(index: 0, count: 1, isPaginating: false))
    }

    private var pages: [ReadingPage] {
        [0, 100, 200].map { .init(attributedText: NSAttributedString(string: "text"), plainText: "text", offset: $0, renderHeight: 100) }
    }
    func testPageBoundariesAndEmptyDocument() {
        for (offset, index) in [(-1, 0), (0, 0), (99, 0), (100, 1), (250, 2)] {
            XCTAssertEqual(ReaderNavigationResolver.pageIndex(at: offset, in: pages), index)
        }
        XCTAssertEqual(ReaderNavigationResolver.pageIndex(at: 99, in: []), 0)
    }
    func testMalformedChapterPageCannotIndexOutsidePages() {
        let negative = ReaderChapter(id: 0, title: "bad", location: -10)
        let oversized = ReaderChapter(id: 1, title: "bad", location: 500)
        XCTAssertEqual(ReaderNavigationResolver.chapterOffset(negative, pages: pages, length: 300), 0)
        XCTAssertEqual(ReaderNavigationResolver.chapterOffset(oversized, pages: pages, length: 300), 200)
        XCTAssertEqual(ReaderNavigationResolver.chapterOffset(oversized, pages: [], length: 0), 0)
        let precise = ReaderChapter(id: 2, title: "same page", location: 0, offset: 80)
        XCTAssertEqual(ReaderNavigationResolver.chapterOffset(precise, pages: pages, length: 300), 80)
    }
    func testChapterNavigationBeforeFirstAndAfterLast() {
        XCTAssertEqual(ReaderNavigationResolver.adjacentChapterIndex(starts: [10, 80], position: 0, direction: 1), 0)
        XCTAssertNil(ReaderNavigationResolver.adjacentChapterIndex(starts: [10, 80], position: 0, direction: -1))
        XCTAssertEqual(ReaderNavigationResolver.adjacentChapterIndex(starts: [10, 80], position: 90, direction: -1), 0)
        XCTAssertNil(ReaderNavigationResolver.adjacentChapterIndex(starts: [10, 80], position: 90, direction: 1))
    }
    func testChapterProgressHandlesPrefaceFinalAndInvalidMarkers() {
        let markers = [(offset: -5, title: "bad"), (offset: 20, title: "A"), (offset: 60, title: "B"), (offset: 900, title: "bad")]
        let preface = ReaderNavigationResolver.chapterSnapshot(markers: markers, position: 10, length: 100, fallbackTitle: "book")
        XCTAssertEqual(preface.title, "book"); XCTAssertEqual(preface.progress, 0.5)
        let last = ReaderNavigationResolver.chapterSnapshot(markers: markers, position: 80, length: 100, fallbackTitle: "book")
        XCTAssertEqual(last.title, "B"); XCTAssertEqual(last.progress, 0.5)
    }
}
