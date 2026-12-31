import XCTest
import SwiftUI
import Foundation
@testable import ReaderMac

@MainActor final class MacPlaybackRestartTests: XCTestCase {
    private func wav() -> Data {
        let count = 24_000 * 2 * 4
        var result = Data("RIFF".utf8)
        func u32(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { result.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { result.append(contentsOf: $0) } }
        u32(UInt32(count + 36)); result.append(Data("WAVEfmt ".utf8)); u32(16)
        u16(1); u16(1); u32(24_000); u32(48_000); u16(2); u16(16)
        result.append(Data("data".utf8)); u32(UInt32(count)); result.append(Data(repeating: 0, count: count))
        return result
    }
    func testChapterMenuBrowsesWithoutStoppingOrSeekingOriginalAudio() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let text = "第一章 初见\n" + String(repeating: "原章节正文。", count: 20)
            + "\n第二章 再见\n" + String(repeating: "第二章正文。", count: 20)
            + "\n第三章 结束\n末章正文。"
        let url = root.appendingPathComponent("book.txt")
        try text.write(to: url, atomically: true, encoding: .utf8)
        let book = MacBook(id: UUID(), title: "Chapter playback", fileName: "book.txt", addedAt: Date())
        let key = "ReaderMac.txt.offset.\(book.id.uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let audio = wav()
        let player = MacAzureSpeechPlayer(credential: { "offline" }, cache: MacAzureAudioCache(directory: root.appendingPathComponent("audio"))) { _,_,_,_,_ in
            .init(wav: audio, timings: [])
        }
        defer { player.stop() }
        let host = NSHostingView(rootView: MacEPUBReader(book: book, url: url, speech: player))
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        func containsText(_ view: NSView) -> Bool {
            if let view = view as? NSTextView, view.string.contains("第一章") { return true }
            return view.subviews.contains(where: containsText)
        }
        for _ in 0..<250 {
            host.layoutSubtreeIfNeeded()
            if containsText(host) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(containsText(host), "Reader must finish loading before transport assertions")
        player.start(source: text as NSString, offset: 0, region: "eastasia", voice: "offline", rate: 1)
        for _ in 0..<200 where player.phase == .loading { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(player.phase, .playing)
        let original = player.activeRange
        ReaderMacPlaybackHub.shared.playbackChapter(.nextChapter)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertGreaterThan(UserDefaults.standard.integer(forKey: key), 0, "Menu must actually change the reading chapter")
        XCTAssertEqual(player.phase, .playing)
        XCTAssertEqual(player.activeRange, original, "Browsing must not seek audio into the new chapter")
        player.pause()
        ReaderMacPlaybackHub.shared.playbackChapter(.previousChapter)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(player.phase, .paused)
        XCTAssertEqual(player.activeRange, original)
    }

    func testPausedVoiceChangePreservesPositionAndDoesNotAutoplay() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var requests: [String] = []
        let audio = wav()
        let player = MacAzureSpeechPlayer(credential: { "offline-test" }, cache: MacAzureAudioCache(directory: folder)) { text,_,_,_,_ in
            requests.append(text)
            return .init(wav: audio, timings: [
                .init(range: NSRange(location: 0, length: 1), startTime: 0),
                .init(range: NSRange(location: 20, length: 1), startTime: 0)])
        }
        defer { player.stop() }
        let text = String(repeating: "甲乙丙丁戊", count: 20) as NSString
        player.start(source: text, offset: 0, region: "northcentralus", voice: "voiceA", rate: 1)
        for _ in 0..<200 where player.phase == .loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.phase, .playing)
        player.pause()
        let pausedPosition = try XCTUnwrap(player.activeRange?.location)
        XCTAssertEqual(pausedPosition, 20)
        player.restart(voice: "voiceB", rate: 1.2)
        for _ in 0..<200 where player.phase == .loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.phase, .paused)
        XCTAssertEqual(requests.last, text.substring(from: pausedPosition))
        player.resume()
        XCTAssertEqual(player.phase, .playing)
    }
    func testStartingSecondPlayerStopsFirstEvenAcrossWindows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = wav()
        func make() -> MacAzureSpeechPlayer {
            MacAzureSpeechPlayer(credential: { "offline" }, cache: MacAzureAudioCache(directory: root)) { _,_,_,_,_ in
                .init(wav: audio, timings: [])
            }
        }
        let a = make(), b = make()
        defer { a.stop(); b.stop() }
        a.start(source: "first" as NSString, offset: 0, region: "eastasia", voice: "a", rate: 1)
        for _ in 0..<200 where a.phase == .loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(a.phase, .playing)
        b.start(source: "second" as NSString, offset: 0, region: "eastasia", voice: "b", rate: 1)
        XCTAssertEqual(a.phase, .idle)
        for _ in 0..<200 where b.phase == .loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(b.phase, .playing)
        a.stop()
        XCTAssertEqual(b.phase, .playing)
    }

    func testStressRapidStartPauseStopRejectsLateSynthesis() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = wav()
        var requests = 0
        var completions = 0
        let player = MacAzureSpeechPlayer(credential: { "offline" }, cache: MacAzureAudioCache(directory: root)) { _,_,_,_,_ in
            requests += 1
            // Intentionally finish even after cancellation to simulate a late response.
            try? await Task.sleep(for: .milliseconds(30))
            completions += 1
            return .init(wav: audio, timings: [])
        }
        defer { player.stop() }
        for i in 0..<50 {
            player.start(source: "压力测试第\(i)段" as NSString, offset: 0, region: "eastasia", voice: "a", rate: 1)
            for _ in 0..<200 where requests <= i {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(requests, i + 1, "必须先进入合成，再测试停止竞态")
            if i.isMultiple(of: 2) { player.pause() }
            player.stop()
            XCTAssertEqual(player.phase, .idle)
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(player.phase, .idle, "停止后的迟到合成不能恢复播放")
        XCTAssertNil(player.activeRange)
        XCTAssertGreaterThan(requests, 0)
        XCTAssertEqual(completions, requests)
    }

}
