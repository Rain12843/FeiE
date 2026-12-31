import XCTest
import WebKit
@testable import ReaderMac

@MainActor final class MacRealHighlightTests: XCTestCase {
    func testZheTianChapter114RenderedHighlightTracksActualParagraph() async throws {
        guard let directory = ProcessInfo.processInfo.environment["READER_EPUB_FIXTURES"] else { throw XCTSkip("请设置 READER_EPUB_FIXTURES") }
        let source = URL(fileURLWithPath: directory).appendingPathComponent("遮天.epub")
        guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("本地遮天样本不可用") }
        let package = try PublisherEPUBPackage.prepare(source)
        let document = try MacEPUBFastParser.readDocument(from: source)
        let mapper = ReaderEPUBLocatorMapper(document: document, digest: "zhetian-highlight-test")
        let phrase = "为了几件青铜器"
        let offset = (document.text as NSString).range(of: phrase).location
        XCTAssertNotEqual(offset, NSNotFound)
        let locator = mapper.locator(at: offset)
        let file = try XCTUnwrap(package.spine.first { $0.path.hasSuffix("/" + locator.spineHref) })
        let coordinator = PublisherWebCoordinator()
        let config = WKWebViewConfiguration(); coordinator.configure(config)
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1080, height: 700), configuration: config)
        web.navigationDelegate = coordinator
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = web; window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        func js(_ code: String) async throws -> Any {
            try await withCheckedThrowingContinuation { continuation in
                web.evaluateJavaScript(code, in: nil, in: .defaultClient) { continuation.resume(with: $0) }
            }
        }
        func coloredCenter(_ image: NSImage, reference: Bool) throws -> Double {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
            var sum = 0.0, count = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 3) {
                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    // WebKit snapshots carry a display profile; magenta converts to sRGB
                    // with a nonzero green channel (~0.25 on this display).
                    let match = reference ? (c.redComponent > 0.9 && c.blueComponent > 0.9 && c.greenComponent < 0.4)
                        : (c.redComponent > 0.95 && c.greenComponent > 0.8 && c.greenComponent < 0.96 && c.blueComponent > 0.6 && c.blueComponent < 0.85)
                    if match { sum += Double(y); count += 1 }
                }
            }
            XCTAssertGreaterThan(count, 50, "必须实际渲染高亮，不能以隐藏高亮通过")
            return sum / Double(max(1, count)) / (Double(bitmap.pixelsHigh) / 700)
        }
        for scale: CGFloat in [20.0/18, 1, 1.35] {
            coordinator.update(view: web, file: file, root: package.root, anchor: nil,
                spoken: locator, spokenLength: 3, fontScale: scale, darkMode: false)
            for _ in 0..<250 {
                if !web.isLoading, (try? await js("!!window.__readerAnchor?.speechRange()")) as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(150))
            let text = try await js("window.__readerAnchor.speechRange().toString()") as! String
            XCTAssertTrue(text.contains(phrase))
            let duringScroll = try await js("""
            (()=>{window.scrollBy(0,-13);const text=window.__readerAnchor.speechRange().getClientRects()[0];
            const mark=document.querySelector('#reader-speech-overlay>div').getBoundingClientRect();
            return Math.abs(text.top-mark.top);})()
            """) as! Double
            print("[RealHighlight] synchronous scroll drift=\(duringScroll)")
            XCTAssertLessThan(duringScroll, 2, "滚动发生时高亮必须随文字一起移动，不能等待下一次脚本回绘")
            try await Task.sleep(for: .milliseconds(100))
            let painted = try await web.takeSnapshot(configuration: nil)
            let attachment = XCTAttachment(image: painted); attachment.name = "实书字号倍率\(scale)"; attachment.lifetime = .keepAlways; add(attachment)
            _ = try await js("""
            (()=>{const r=window.__readerAnchor.speechRange();
            window.testParagraph=r.startContainer.nodeType===1?r.startContainer:r.startContainer.parentElement;
            window.testParagraph.style.setProperty('background-color','rgb(255,0,255)','important');
            document.getElementById('reader-speech-overlay').style.setProperty('display','none','important');})()
            """)
            try await Task.sleep(for: .milliseconds(100))
            let reference = try await web.takeSnapshot(configuration: nil)
            let referenceAttachment = XCTAttachment(image: reference); referenceAttachment.name = "段落参考\(scale)"; referenceAttachment.lifetime = .keepAlways; add(referenceAttachment)
            print("[Reference]", try await js("({tag:window.testParagraph.tagName,color:getComputedStyle(window.testParagraph).backgroundColor,text:window.testParagraph.textContent.slice(0,50)})"))
            let actualCenter = try coloredCenter(painted, reference: false)
            let referenceCenter = try coloredCenter(reference, reference: true)
            print("[RealHighlight] scale=\(scale) painted=\(actualCenter) paragraph=\(referenceCenter) delta=\(actualCenter-referenceCenter)")
            XCTAssertEqual(actualCenter, referenceCenter, accuracy: 5, "高亮像素必须与出版方段落的真实渲染位置一致")
            _ = try await js("window.testParagraph.style.removeProperty('background-color');document.getElementById('reader-speech-overlay').style.removeProperty('display')")
        }
    }
}
