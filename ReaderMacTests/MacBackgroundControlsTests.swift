import XCTest
import MediaPlayer
@testable import ReaderMac

@MainActor
final class MacBackgroundControlsTests: XCTestCase {
    func testRemoteCommandsTargetPlaybackAfterFocusIsCleared() {
        let hub = ReaderMacPlaybackHub.shared
        let playing = UUID(), focused = UUID()
        defer { hub.detach(sessionID: playing); hub.detach(sessionID: focused) }
        hub.attach(sessionID: playing, title: "朗读书籍")
        hub.update(sessionID: playing, title: "朗读书籍", chapter: "第一章", progress: 0.2,
                   phase: .playing, voice: "晓晓", rate: 1)
        hub.attach(sessionID: focused, title: "其他书籍")
        hub.clearFocus()
        let pause = expectation(forNotification: .readerMacPauseSpeech, object: nil) {
            $0.userInfo?["sessionID"] as? UUID == playing
        }
        XCTAssertTrue(hub.remoteControl(.pause))
        wait(for: [pause], timeout: 1)
        hub.update(sessionID: playing, title: "朗读书籍", chapter: "第一章", progress: 0.2,
                   phase: .paused, voice: "晓晓", rate: 1)
        let resume = expectation(forNotification: .readerMacPlaySpeech, object: nil) {
            $0.userInfo?["sessionID"] as? UUID == playing
        }
        XCTAssertTrue(hub.remoteControl(.toggle))
        wait(for: [resume], timeout: 1)
    }

    func testLoadingTogglePausesInsteadOfCancelling() {
        let hub = ReaderMacPlaybackHub.shared, id = UUID()
        defer { hub.detach(sessionID: id) }
        hub.update(sessionID: id, title: "书籍", chapter: "章", progress: 0,
                   phase: .loading, voice: "晓晓", rate: 1)
        let pause = expectation(forNotification: .readerMacPauseSpeech, object: nil) {
            $0.userInfo?["sessionID"] as? UUID == id
        }
        XCTAssertTrue(hub.remoteControl(.toggle))
        wait(for: [pause], timeout: 1)
    }

    func testBackgroundChapterCommandDoesNotFollowFocusedWindow() {
        let hub = ReaderMacPlaybackHub.shared, a = UUID(), b = UUID()
        defer { hub.detach(sessionID: a); hub.detach(sessionID: b) }
        hub.update(sessionID: a, title: "A", chapter: "章", progress: 0,
                   phase: .playing, voice: "晓晓", rate: 1)
        hub.attach(sessionID: b, title: "B")
        let chapter = expectation(forNotification: .readerMacReaderCommand, object: nil) {
            $0.userInfo?["sessionID"] as? UUID == a &&
            $0.userInfo?["command"] as? String == ReaderMacReaderCommand.nextChapter.rawValue
        }
        hub.playbackChapter(.nextChapter)
        wait(for: [chapter], timeout: 1)
    }

    func testSystemMetadataAndCleanup() {
        let hub = ReaderMacPlaybackHub.shared, id = UUID()
        defer { hub.detach(sessionID: id) }
        hub.update(sessionID: id, title: "测试书", chapter: "第二章", progress: 0.3,
                   phase: .playing, voice: "晓晓", rate: 1.3)
        let center = MPNowPlayingInfoCenter.default()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "测试书")
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, "第二章")
        XCTAssertEqual(center.playbackState, .playing)
        XCTAssertNil(center.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration])
        hub.update(sessionID: id, title: "测试书", chapter: "第二章", progress: 0.3,
                   phase: .paused, voice: "晓晓", rate: 1.3)
        XCTAssertEqual(center.playbackState, .paused)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        hub.update(sessionID: id, title: "测试书", chapter: "第二章", progress: 0.3,
                   phase: .idle, voice: "晓晓", rate: 1.3)
        XCTAssertNil(center.nowPlayingInfo)
        XCTAssertEqual(center.playbackState, .stopped)
        XCTAssertFalse(MPRemoteCommandCenter.shared().playCommand.isEnabled)
        XCTAssertFalse(hub.remoteControl(.play))
    }
}
