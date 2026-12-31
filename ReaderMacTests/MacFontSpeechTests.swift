import XCTest
import WebKit
@testable import ReaderMac

@MainActor final class MacFontSpeechTests: XCTestCase {
    func testFontChangesKeepCurrentSpeechVisibleAndAligned() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paragraphs = (0..<65).map { i in
            "<p id='p\(i)'><span id='w\(i)'>第\(i)段开始。</span>" + String(repeating: "调整字号时应该持续对应正在朗读的文字，不可跳到其他段落。", count: 7) + "段落结束。</p>"
        }.joined()
        let file = root.appendingPathComponent("chapter.html")
        try Data("<html><head><meta charset='utf-8'><style>body{font-size:18px;line-height:1.7;margin:24px;}p{margin:0 0 20px}</style></head><body>\(paragraphs)</body></html>".utf8).write(to: file)
        let coordinator = PublisherWebCoordinator()
        let config = WKWebViewConfiguration(); coordinator.configure(config)
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        web.navigationDelegate = coordinator
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = web; window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        func js(_ code: String) async throws -> Any {
            try await withCheckedThrowingContinuation { continuation in
                web.evaluateJavaScript(code, in: nil, in: .defaultClient) { continuation.resume(with: $0) }
            }
        }
        let text = "第32段开始。调整字号时应该持续对应正在朗读的文字，不可跳到其他段落。"
        let document = EPUBParser.Document(text: text, headings: [], styles: [], pageBreaks: [],
            spineRanges: [.init(href: "chapter.html", startUTF16: 0, lengthUTF16: (text as NSString).length)])
        var locator: ReaderEPUBLocator? = ReaderEPUBLocatorMapper(document: document, digest: "font-test").locator(at: 0)
        func update(_ scale: CGFloat) {
            coordinator.update(view: web, file: file, root: root, anchor: nil,
                spoken: locator, spokenLength: 7, fontScale: scale, darkMode: false)
        }
        update(1)
        for _ in 0..<250 {
            if !web.isLoading, web.url != nil,
               (try? await js("!!window.__readerAnchor?.speechRange()")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        for scale: CGFloat in [1, 1.6, 0.75, 1.35, 1] {
            update(scale)
            try await Task.sleep(for: .milliseconds(160))
            let result = try await js("""
            (()=>{
              const p=document.getElementById('p32'), word=document.createRange();
              word.selectNodeContents(document.getElementById('w32')); 
              const r=document.getElementById('w32').getBoundingClientRect(), raw=word.getBoundingClientRect();
              const range=window.__readerAnchor.speechRange();
              const rects=range ? Array.from(range.getClientRects()).filter(x=>x.width && x.height && x.bottom>=0 && x.top<=innerHeight) : [];
              const marks=Array.from(document.querySelectorAll('#reader-speech-overlay>div')).map(x=>x.getBoundingClientRect());
              const error=rects.length ? Math.max(...rects.map(x=>Math.min(...marks.map(m=>Math.max(Math.abs(m.top-x.top),Math.abs(m.bottom-x.bottom),0,m.left-x.left,x.right-m.right))))) : -1;
              return {top:r.top,bottom:r.bottom,rawTop:raw.top,rawHeight:raw.height,height:r.height,aligned:error,visible:rects.length,text:range?.toString() || ''};
            })()
            """) as! [String: Any]
            print("[FontSpeech] scale=\(scale) top=\(result["top"]!) bottom=\(result["bottom"]!) alignment=\(result["aligned"]!) rawTop=\(result["rawTop"]!) rawHeight=\(result["rawHeight"]!) height=\(result["height"]!)")
            XCTAssertTrue((result["text"] as? String)?.hasPrefix("第32段开始。") == true)
            XCTAssertGreaterThan(result["bottom"] as? Double ?? -1, 0, "Current speech must remain visible after shrinking")
            XCTAssertLessThan(result["top"] as? Double ?? 1000, 540, "Current speech must remain visible after enlarging")
            XCTAssertGreaterThan(result["visible"] as? Int ?? 0, 0)
            XCTAssertLessThan(result["aligned"] as? Double ?? 100, 2)
        }
        // Scrolling must move the existing overlay in the same compositor frame,
        // before JavaScript gets a scroll event or requestAnimationFrame callback.
        for delta in [-13, 27, -9] {
            let drift = try await js("""
            (()=>{window.scrollBy(0,\(delta));
              const text=window.__readerAnchor.speechRange().getClientRects()[0];
              const mark=document.querySelector('#reader-speech-overlay>div').getBoundingClientRect();
              return Math.abs(text.top-mark.top);})()
            """) as! Double
            XCTAssertLessThan(drift, 2, "Scrolling must not leave the highlight at its previous viewport position")
        }
        // A new word arrives while zoom/reflow work is still queued. The live
        // range must win, even if earlier font changes scheduled a repaint.
        update(1.6)
        let nextText = "第33段开始。调整字号时应该持续对应正在朗读的文字，不可跳到其他段落。"
        let nextDocument = EPUBParser.Document(text: String(repeating: "前", count: 100) + nextText,
            headings: [], styles: [], pageBreaks: [],
            spineRanges: [.init(href: "chapter.html", startUTF16: 0, lengthUTF16: 100 + (nextText as NSString).length)])
        locator = ReaderEPUBLocatorMapper(document: nextDocument, digest: "font-test").locator(at: 100)
        update(0.75); update(1.35)
        try await Task.sleep(for: .milliseconds(180))
        let latest = try await js("window.__readerAnchor.speechRange()?.toString()") as? String
        XCTAssertTrue(latest?.hasPrefix("第33段开始。") == true, "Queued reflow must not restore the old spoken paragraph")
        let currentY = try await js("document.getElementById('w33').getBoundingClientRect().top") as! Double
        XCTAssertGreaterThan(currentY, 0); XCTAssertLessThan(currentY, 400)
        let attachment = XCTAttachment(image: try await web.takeSnapshot(configuration: nil))
        attachment.name = "连续缩放后最新朗读段落"; attachment.lifetime = .keepAlways; add(attachment)

        // Explicit manual browsing disables follow, including reflow callbacks.
        coordinator.followsSpeech = false
        update(1)
        _ = try await js("window.__readerAnchor.setFollowing(false);window.scrollTo(0,0)")
        update(1.6)
        try await Task.sleep(for: .milliseconds(180))
        let manualY = try await js("window.scrollY") as! Double
        XCTAssertLessThan(manualY, 5, "Font changes must not pull manual browsing back to speech")
        let manualText = try await js("window.__readerAnchor.speechRange()?.toString()") as? String
        XCTAssertTrue(manualText?.hasPrefix("第33段开始。") == true)

        // Stop during a queued refresh: neither resize nor old callbacks repaint.
        update(0.75)
        locator = nil
        update(1.35)
        try await Task.sleep(for: .milliseconds(180))
        let layers = try await js("document.querySelectorAll('#reader-speech-overlay').length") as? Int
        XCTAssertEqual(layers, 0)
    }
}
