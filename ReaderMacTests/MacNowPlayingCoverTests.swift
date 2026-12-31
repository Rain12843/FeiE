import XCTest
import AppKit
import MediaPlayer
@testable import ReaderMac

@MainActor final class MacNowPlayingCoverTests: XCTestCase {
    private func cover(_ color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 120, height: 180))
        image.lockFocus()
        color.setFill()
        NSRect(x: 0, y: 0, width: 120, height: 180).fill()
        image.unlockFocus()
        return image
    }

    func testArtworkFollowsPlayingBookAndSurvivesPause() throws {
        let hub = ReaderMacPlaybackHub.shared
        let a = UUID(), b = UUID()
        defer { hub.detach(sessionID: a); hub.detach(sessionID: b) }
        let red = cover(.red), blue = cover(.blue)
        func update(_ id: UUID, _ title: String, _ phase: MacAzureSpeechPlayer.Phase, _ image: NSImage?) {
            hub.update(sessionID: id, title: title, chapter: "第一章", progress: 0.2,
                       phase: phase, voice: "晓晓", rate: 1, cover: image)
        }
        func artwork() throws -> MPMediaItemArtwork {
            try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        }
        update(a, "A", .playing, red)
        let first = try artwork()
        let bitmap = try XCTUnwrap(first.image(at: NSSize(width: 512, height: 512))?.tiffRepresentation)
        hub.attach(sessionID: b, title: "B")
        update(b, "B", .idle, blue)
        XCTAssertTrue(try artwork() === first, "聚焦其他书籍不能替换正在朗读的封面")
        update(a, "A", .paused, red)
        XCTAssertTrue(try artwork() === first, "暂停复用封面，不重复生成")
        update(b, "B", .playing, blue)
        let second = try artwork()
        XCTAssertFalse(second === first)
        XCTAssertNotEqual(second.image(at: NSSize(width: 512, height: 512))?.tiffRepresentation, bitmap)
        update(b, "B", .idle, blue)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
    }

    func testLateCoverReplacesFallbackWithoutPlaybackChange() throws {
        let controller = ReaderMacNowPlayingController.shared
        let id = UUID()
        defer { controller.clear() }
        controller.update(sessionID: id, title: "无封面书籍", chapter: "章", phase: .playing)
        let center = MPNowPlayingInfoCenter.default()
        let fallback = try XCTUnwrap(center.nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        XCTAssertNotNil(fallback.image(at: NSSize(width: 512, height: 512)))
        controller.update(sessionID: id, title: "无封面书籍", chapter: "章", phase: .playing, cover: cover(.green))
        let actual = try XCTUnwrap(center.nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        XCTAssertFalse(actual === fallback)
        controller.update(sessionID: UUID(), title: "下一本无封面", chapter: "章", phase: .playing)
        let next = try XCTUnwrap(center.nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        XCTAssertFalse(next === actual, "无封面书籍不能残留前一本封面")
    }
}
