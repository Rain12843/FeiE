import XCTest
import SwiftUI
import WebKit
@testable import ReaderMac

@MainActor final class MacPublisherLinkTests: XCTestCase {
    private func web(in view: NSView) -> WKWebView? {
        if let web = view as? WKWebView { return web }
        return view.subviews.compactMap { web(in: $0) }.first
    }

    private func script(_ code: String, in web: WKWebView) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript(code, in: nil, in: .defaultClient) { continuation.resume(with: $0) }
        }
    }

    func testCrossChapterFragmentUpdatesProgressAndNextChapter() async throws {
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
        var linkCount = 0
        func reader(command: MacEPUBPageCommand? = nil, navigation: Int? = nil, request: UUID? = nil) -> PublisherEPUBReaderView {
            PublisherEPUBReaderView(url: source, title: "Links", document: document, initialOffset: 0,
                spokenOffset: nil, onPositionChange: { positions.append($0) }, onReturnToReader: { _ in },
                onSpeakAt: { spoken.append($0) }, embedded: true, navigationOffset: navigation, navigationID: request, spineCommand: command,
                onLinkNavigation: { linkCount += 1 })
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
        _ = try await script("document.getElementById('next').click()", in: browser)
        for _ in 0..<250 {
            if browser.url?.lastPathComponent == "b.html", !browser.isLoading { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(browser.url?.lastPathComponent, "b.html")
        let bStart = try XCTUnwrap(document.spineRanges.first(where: { $0.href == "b.html" })).startUTF16
        XCTAssertTrue(positions.contains(where: { $0 >= bStart }), "Cross-chapter link must publish the new chapter position")
        let scrollY = try await script("window.scrollY", in: browser) as? Double ?? 0
        XCTAssertGreaterThan(scrollY, 500)
        let coordinator = try XCTUnwrap(browser.navigationDelegate as? PublisherWebCoordinator)
        XCTAssertEqual(coordinator.current?.lastPathComponent, "b.html")
        XCTAssertFalse(coordinator.acceptsMessage(from: browser.url!.deletingLastPathComponent().appendingPathComponent("a.html")))
        _ = try await script("window.__readerAnchor.position({clientX:20,clientY:30},true)", in: browser)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(spoken.contains(where: { $0 >= bStart }))
        XCTAssertEqual(ReaderEPUBLocationStore.latest(digest: digest)?.spineHref, "b.html")
        _ = try await script("document.getElementById('same').click()", in: browser)
        try await Task.sleep(for: .milliseconds(500))
        let sameScroll = try await script("window.scrollY", in: browser) as? Double ?? 0
        XCTAssertGreaterThan(sameScroll, scrollY + 300)
        XCTAssertEqual(browser.url?.fragment, "again")
        XCTAssertEqual(ReaderEPUBLocationStore.latest(digest: digest)?.spineHref, "b.html")
        XCTAssertEqual(linkCount, 2)
        host.rootView = reader(command: MacEPUBPageCommand(1))
        for _ in 0..<250 {
            host.layoutSubtreeIfNeeded()
            if browser.url?.lastPathComponent == "c.html", !browser.isLoading { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(browser.url?.lastPathComponent, "c.html", "Next chapter must start from B, not stale A")
        host.rootView = reader(navigation: bStart, request: UUID())
        for _ in 0..<250 {
            host.layoutSubtreeIfNeeded()
            if browser.url?.lastPathComponent == "b.html", !browser.isLoading { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(150))
        _ = try await script("window.scrollTo(0,900)", in: browser)
        let scrolled = try await script("window.scrollY", in: browser) as! Double
        XCTAssertGreaterThan(scrolled, 500)
        host.rootView = reader(navigation: bStart, request: UUID())
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(browser.url?.lastPathComponent, "b.html")
        let returned = try await script("window.scrollY", in: browser) as! Double
        XCTAssertLessThan(returned, 100, "Clicking the same search result again must repeat the jump")
    }
}
