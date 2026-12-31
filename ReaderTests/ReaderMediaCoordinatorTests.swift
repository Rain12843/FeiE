import XCTest
import UIKit
@testable import Reader

@MainActor final class ReaderMediaCoordinatorTests: XCTestCase {
    private func snapshot(playing: Bool = true, chapter: String = "A", book: String = "book") -> ReaderMediaCoordinator.Snapshot {
        .init(bookID: book, title: "title", author: nil, chapter: chapter, progress: 0.3,
              currentPage: 1, totalPages: 10, playing: playing, buffering: false, coverSource: "cover", isDark: false)
    }
    func testLateArtworkPublishesLatestPauseAndChapter() async throws {
        var pending: CheckedContinuation<UIImage?, Never>?
        let started = expectation(description: "cover started")
        let completed = expectation(description: "cover published")
        var states: [ReaderMediaCoordinator.Snapshot] = []
        let coordinator = ReaderMediaCoordinator(publish: { s, image, _, _ in
            states.append(s)
            if image != nil { completed.fulfill() }
        }, clear: { _ in }, retireLegacy: { _ in }, writeCover: { _, _ in
            await withCheckedContinuation { pending = $0; started.fulfill() }
        })
        coordinator.synchronize(snapshot(), coverProvider: { nil })
        await fulfillment(of: [started], timeout: 1)
        coordinator.synchronize(snapshot(playing: false, chapter: "B"), coverProvider: { XCTFail("same cover must not decode again"); return nil })
        pending?.resume(returning: UIImage())
        await fulfillment(of: [completed], timeout: 1)
        XCTAssertEqual(states.last?.chapter, "B")
        XCTAssertEqual(states.last?.playing, false)
        coordinator.end(bookID: "book")
    }
    func testEndingSessionRejectsLateArtwork() async throws {
        var pending: CheckedContinuation<UIImage?, Never>?
        let started = expectation(description: "cover started")
        var publications = 0, cleared: [String] = []
        let coordinator = ReaderMediaCoordinator(publish: { _, _, _, _ in publications += 1 },
            clear: { cleared.append($0) }, retireLegacy: { _ in }, writeCover: { _, _ in
                await withCheckedContinuation { pending = $0; started.fulfill() }
            })
        coordinator.synchronize(snapshot(), coverProvider: { nil })
        await fulfillment(of: [started], timeout: 1)
        coordinator.end(bookID: "book")
        pending?.resume(returning: UIImage())
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(cleared, ["book"])
        XCTAssertFalse(coordinator.started)
    }
    func testUnchangedProgressDoesNotDecodeOrRepublish() {
        var publications = 0, decodes = 0
        let coordinator = ReaderMediaCoordinator(publish: { _,_,_,_ in publications += 1 },
            clear: { _ in }, retireLegacy: { _ in }, writeCover: { _, _ in nil })
        for _ in 0..<100 {
            coordinator.synchronize(snapshot(), coverProvider: { decodes += 1; return nil })
        }
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(decodes, 1)
        coordinator.end(bookID: "book")
    }
    func testLegacyCleanupWaitsAndKeepsBookScope() async {
        var pending: CheckedContinuation<Void, Never>?
        var ended: [String?] = []
        let started = expectation(description: "cleanup started")
        let manager = ReaderLiveActivityManager(endActivities: { book in
            ended.append(book)
            if ended.count == 1 { await withCheckedContinuation { pending = $0; started.fulfill() } }
        })
        manager.end(bookID: "old-book")
        manager.end()
        await fulfillment(of: [started], timeout: 1)
        XCTAssertEqual(ended.count, 1)
        pending?.resume()
        await manager.waitForPendingUpdates()
        XCTAssertEqual(ended.count, 2)
        XCTAssertEqual(ended[0], "old-book")
        XCTAssertNil(ended[1])
    }
}
