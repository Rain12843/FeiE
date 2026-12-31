import XCTest
import SwiftUI
import WebKit
@testable import ReaderMac

@MainActor final class MacSpeechNavigationTests: XCTestCase {
    private func web(in view: NSView) -> WKWebView? {
        if let web = view as? WKWebView { return web }
        return view.subviews.compactMap { web(in: $0) }.first
    }

    private func script(_ code: String, in web: WKWebView) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript(code, in: nil, in: .defaultClient) { continuation.resume(with: $0) }
        }
    }

    func testChapterNavigationWinsOverContinuingSpeech() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let opf = "<package><manifest><item id='a' href='a.html'/><item id='b' href='b.html'/><item id='c' href='c.html'/></manifest><spine><itemref idref='a'/><itemref idref='b'/><itemref idref='c'/></spine></package>"
        try Data(opf.utf8).write(to: root.appendingPathComponent("book.opf"))
        let chapters = [
            "<p>第一章开始的正文。</p><a id='next' href='b.html#target'>前往第二章目标</a>",
            "<p>第二章开头正文。</p><div style='height:1200px'></div><p id='target'>第二章目标段落独有文字。继续阅读这里的内容。</p><a id='same' href='#again'>本章另一个位置</a><div style='height:700px'></div><p id='again'>第二章另一个锚点正文。</p><div style='height:1000px'></div>",
            "<p>第三章正文，只在第三章出现。</p>"
        ]
        for (i, name) in ["a", "b", "c"].enumerated() {
            try Data(("<html><head><meta charset='utf-8'/></head><body>" + chapters[i] + "</body></html>").utf8)
                .write(to: root.appendingPathComponent(name + ".html"))
        }
        let source = root.appendingPathComponent("sample.epub")
        let zip = Process(); zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = root; zip.arguments = ["-q", source.path, "book.opf", "a.html", "b.html", "c.html"]
        try zip.run(); zip.waitUntilExit(); XCTAssertEqual(zip.terminationStatus, 0)
        let document = try EPUBParser.readDocument(from: source)
        let digest = try ReaderEPUBLocatorMapper.digest(for: source)
        defer { UserDefaults.standard.removeObject(forKey: "ReaderEPUB.locator.v1.\(digest)") }
        var positions: [Int] = []
        var spoken: [Int] = []
        var manualScrollCount = 0
        var linkCount = 0
        var chapterCount = 0
        func reader(command: MacEPUBPageCommand? = nil, spokenOffset: Int? = 1, sessionID: UUID? = nil) -> PublisherEPUBReaderView {
            PublisherEPUBReaderView(url: source, title: "Links", document: document, initialOffset: 0,
                spokenOffset: spokenOffset, onPositionChange: { positions.append($0) }, onReturnToReader: { _ in },
                onSpeakAt: { spoken.append($0) }, embedded: true, spineCommand: command,
                onLinkNavigation: { linkCount += 1 },
                onManualScroll: { manualScrollCount += 1 }, speechSessionID: sessionID, onChapterNavigation: { chapterCount += 1 })
        }
        let host = NSHostingView(rootView: reader())
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        for _ in 0..<250 {
            host.layoutSubtreeIfNeeded()
            if let web = web(in: host), web.url?.lastPathComponent == "a.html", !web.isLoading { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let browser = try XCTUnwrap(web(in: host))
        let command = MacEPUBPageCommand(1)
        host.rootView = reader(command: command)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(browser.url?.lastPathComponent, "b.html")
        host.rootView = reader(command: command, spokenOffset: 2)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(browser.url?.lastPathComponent, "b.html", "后续朗读位置不能夺回手动选择的章节")
        XCTAssertEqual(linkCount, 0, "切章不得调用终止旧朗读的链接回调")
        let previous = MacEPUBPageCommand(-1)
        host.rootView = reader(command: previous, spokenOffset: 3)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(browser.url?.lastPathComponent, "a.html")
        XCTAssertEqual(linkCount, 0)
        XCTAssertEqual(chapterCount, 2)
        let session = UUID()
        host.rootView = reader(command: previous, spokenOffset: 3, sessionID: session)
        try await Task.sleep(for: .milliseconds(100))
        _ = try await script("window.dispatchEvent(new WheelEvent('wheel',{deltaY:600}))", in: browser)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertGreaterThan(manualScrollCount, 0, "真实 DOM 手势应通知阅读器保留手动位置")
        let cStart = try XCTUnwrap(document.spineRanges.first(where: { $0.href == "c.html" })).startUTF16
        host.rootView = reader(command: previous, spokenOffset: cStart, sessionID: session)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(browser.url?.lastPathComponent, "a.html", "手动浏览后音频跨章也不能切换阅读章节")
    }

    func testTXTManualScrollPreservesViewportWhileHighlightAdvances() async throws {
        let harness = ReaderMacTests.Harness()
        defer { harness.dispose() }
        var manualCount = 0
        harness.coordinator.owner?.onManualScroll = { manualCount += 1 }
        harness.coordinator.reloadWindow(around: 85000)
        try await harness.settle()
        harness.coordinator.noteUserScroll()
        let before = harness.scroll.contentView.bounds.origin.y
        harness.coordinator.updateSpeechHighlight(NSRange(location: 84000, length: 2))
        try await harness.settle()
        XCTAssertEqual(manualCount, 1)
        XCTAssertEqual(harness.scroll.contentView.bounds.origin.y, before, accuracy: 2)
    }

    func testManualScrollWinsOverNextSpokenWord() async throws {
        let browser = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        browser.loadHTMLString("<html><body><p>第一段朗读文字。</p><div style='height:2400px'></div><p>手动浏览位置。</p></body></html>", baseURL: nil)
        for _ in 0..<100 { if !browser.isLoading { break }; try await Task.sleep(for: .milliseconds(20)) }
        _ = try await browser.evaluateJavaScript(PublisherAnchorScript.source)
        _ = try await browser.evaluateJavaScript("window.__readerAnchor.setSpeech('第一段朗读文字。',0,'',0,2,1)")
        _ = try await browser.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:600})); window.scrollTo(0,1500)")
        let before = try await browser.evaluateJavaScript("window.scrollY") as! Double
        _ = try await browser.evaluateJavaScript("window.__readerAnchor.setSpeech('朗读文字。',0,'',0,2,2)")
        let after = try await browser.evaluateJavaScript("window.scrollY") as! Double
        XCTAssertGreaterThan(before, 1000)
        XCTAssertEqual(after, before, accuracy: 2, "逐词高亮不能把手动滚动拉回朗读段落")
        let highlight = try await browser.evaluateJavaScript("!!document.getElementById('reader-speech-overlay')") as? Bool
        XCTAssertEqual(highlight, true, "手动浏览只关闭跟随，保留朗读高亮")
        _ = try await browser.evaluateJavaScript("window.__readerAnchor.setFollowing(true); window.__readerAnchor.setSpeech('第一段朗读文字。',0,'',0,2,3)")
        let restarted = try await browser.evaluateJavaScript("window.scrollY") as! Double
        XCTAssertLessThan(restarted, 100, "重新开始朗读可以恢复跟随")
    }
}
