import XCTest
@testable import ReaderMac

@MainActor final class MacPlaybackOwnershipTests: XCTestCase {
    func testFocusingIdleReaderDoesNotReplaceActivePlayback() {
        let hub = ReaderMacPlaybackHub.shared
        let a = UUID(), b = UUID()
        defer { hub.detach(sessionID: a); hub.detach(sessionID: b) }
        hub.attach(sessionID: a, title: "A")
        hub.update(sessionID: a, title: "A", chapter: "one", progress: 0.3, phase: .playing, voice: "voice", rate: 1)
        hub.attach(sessionID: b, title: "B")
        XCTAssertEqual(hub.bookTitle, "A")
        XCTAssertEqual(hub.phase, .playing)
        hub.update(sessionID: a, title: "A", chapter: "two", progress: 0.4, phase: .paused, voice: "voice", rate: 1)
        XCTAssertEqual(hub.chapterTitle, "two")
        XCTAssertEqual(hub.phase, .paused)
    }
    func testCommandsRoutePlaybackAndReadingToTheirOwnWindows() {
        let hub = ReaderMacPlaybackHub.shared
        let a = UUID(), b = UUID()
        defer { hub.detach(sessionID: a); hub.detach(sessionID: b) }
        hub.attach(sessionID: a, title: "A")
        hub.update(sessionID: a, title: "A", chapter: "", progress: 0, phase: .playing, voice: "voice", rate: 1)
        hub.attach(sessionID: b, title: "B")
        let play = expectation(forNotification: .readerMacToggleSpeech, object: nil) {
            $0.userInfo?["sessionID"] as? UUID == a
        }
        let read = expectation(forNotification: .readerMacReaderCommand, object: nil) {
            $0.userInfo?["sessionID"] as? UUID == b
        }
        hub.playPause()
        hub.command(.nextChapter)
        wait(for: [play, read], timeout: 1)
    }

}
