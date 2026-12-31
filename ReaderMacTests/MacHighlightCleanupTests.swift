import XCTest
import WebKit
@testable import ReaderMac

@MainActor final class MacHighlightCleanupTests: XCTestCase {
    func testRealBookDoesNotLeavePreviousParagraphPainted() async throws {
        guard let directory = ProcessInfo.processInfo.environment["READER_EPUB_FIXTURES"] else { throw XCTSkip("请设置 READER_EPUB_FIXTURES") }
        let url = URL(fileURLWithPath: directory).appendingPathComponent("highlight-cleanup.epub")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("真实书籍不可用") }
        let package = try PublisherEPUBPackage.prepare(url)
        let file = try XCTUnwrap(package.spine.first { $0.lastPathComponent == "part0003.html" })
        let config = WKWebViewConfiguration()
        let coordinator = PublisherWebCoordinator()
        coordinator.configure(config)
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1100, height: 600), configuration: config)
        web.navigationDelegate = coordinator
        func script(_ source: String) async throws -> Any {
            try await withCheckedThrowingContinuation { continuation in
                web.evaluateJavaScript(source, in: nil, in: .defaultClient) { continuation.resume(with: $0) }
            }
        }
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web; window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        coordinator.allowedRoot = package.root
        coordinator.current = file
        web.loadFileURL(file, allowingReadAccessTo: package.root)
        for _ in 0..<200 { if !web.isLoading && web.url != nil { break }; try await Task.sleep(for: .milliseconds(20)) }
        _ = try await script(PublisherAnchorScript.source)
        _ = try await script("window.__readerAnchor.setTheme(false);window.__readerAnchor.setSpeech('我成为今天的我',0,'',0,3,1)")
        try await Task.sleep(for: .milliseconds(150))
        _ = try await web.takeSnapshot(configuration: nil)
        _ = try await script("window.__readerAnchor.setSpeech('今年夏季的某天',0.3,'',0,3,2)")
        try await Task.sleep(for: .milliseconds(200))
        let text = try MacEPUBFastParser.readDocument(from: url)
        let mapper = ReaderEPUBLocatorMapper(document: text, digest: "highlight-test")
        let first = (text.text as NSString).range(of: "我成为今天的我").location
        let second = (text.text as NSString).range(of: "今年夏季的某天").location
        var revision = 10
        for offset in stride(from: first, through: second + 80, by: 3) {
            let loc = mapper.locator(at: offset)
            let encoded = String(data: try JSONSerialization.data(withJSONObject: [loc.quote, loc.prefix]), encoding: .utf8)!
            _ = try await script("window.__readerAnchor.setSpeech(\(encoded)[0],\(loc.chapterProgress),'',0,3,\(revision),\(encoded)[1])")
            revision += 1
            try await Task.sleep(for: .milliseconds(20))
        }
        let layers = try await script("document.querySelectorAll('#reader-speech-overlay').length") as? Int
        XCTAssertEqual(layers, 1)
        let image = try await web.takeSnapshot(configuration: nil)
        let attachment = XCTAttachment(image: image); attachment.name = "切到第二段后"; attachment.lifetime = .keepAlways; add(attachment)
        let rect = try await script("(()=>{const r=document.querySelectorAll('p.content')[0].getBoundingClientRect();return [r.x,r.y,r.width,r.height]})()") as! [Double]
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        let scale = Double(bitmap.pixelsWide) / 1100
        var yellow = 0
        for y in Int(rect[1]*scale)..<Int((rect[1]+rect[3])*scale) {
            for x in Int(rect[0]*scale)..<Int((rect[0]+rect[2])*scale) {
                if let color = bitmap.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB),
                   color.redComponent > 0.9, color.greenComponent > 0.7, color.blueComponent < 0.9 { yellow += 1 }
            }
        }
        XCTAssertLessThan(yellow, 10, "前一自然段不能残留黄色像素")
        let active = try await script("(()=>{const r=document.querySelectorAll('p.content')[1].getBoundingClientRect();return [r.x,r.y,r.width,r.height]})()") as! [Double]
        var activeYellow = 0
        for y in Int(active[1]*scale)..<min(bitmap.pixelsHigh, Int((active[1]+active[3])*scale)) {
            for x in Int(active[0]*scale)..<min(bitmap.pixelsWide, Int((active[0]+active[2])*scale)) {
                if let color = bitmap.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB),
                   color.redComponent > 0.9, color.greenComponent > 0.7, color.blueComponent < 0.9 { activeYellow += 1 }
            }
        }
        XCTAssertGreaterThan(activeYellow, 100, "当前段必须确实绘制黄色，不能靠隐藏全部高亮通过")
        coordinator.update(view: web, file: file, root: package.root, anchor: nil,
            spoken: mapper.locator(at: second + 80), spokenLength: 3, fontScale: 1.35, darkMode: false)
        try await Task.sleep(for: .milliseconds(150))
        let aligned = try await script("(()=>{const line=document.querySelector('#reader-speech-overlay>div').getBoundingClientRect(); const r=window.__readerAnchor.speechRange().getClientRects()[0];return Math.abs(line.top-r.top)<2 && Math.abs(line.left-r.left)<2})()") as? Bool
        XCTAssertEqual(aligned, true, "调整字号后高亮层应重新对齐正文")
        _ = try await script("window.__readerAnchor.stopSpeech(10000);window.__readerAnchor.setSpeech('我成为今天的我',0,'',0,3,1)")
        let remaining = try await script("document.querySelectorAll('#reader-speech-overlay').length") as? Int
        XCTAssertEqual(remaining, 0, "停止后旧词更新不能恢复高亮")
    }
}
