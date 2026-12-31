import XCTest
import WebKit
@testable import ReaderMac

@MainActor final class MacPublisherPrecisionTests: XCTestCase {
    func testDoubleClickInRepeatedParagraphUsesClickedTextPosition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("chapter.html")
        let line = "段落开头。" + String(repeating: "重复词", count: 24)
        let lines = Array(repeating: line, count: 6)
        let text = lines.joined(separator: "\n")
        let document = EPUBParser.Document(text: text, headings: [], styles: [], pageBreaks: [],
            spineRanges: [.init(href: "chapter.html", startUTF16: 0, lengthUTF16: text.utf16.count)])
        try Data(("<meta charset=utf-8><body>" + lines.map { "<p>" + $0 + "</p>" }.joined() + "</body>").utf8).write(to: file)
        let mapper = ReaderEPUBLocatorMapper(document: document, digest: "dblclick")
        let c = PublisherWebCoordinator(), config = WKWebViewConfiguration()
        c.configure(config)
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1000, height: 700), configuration: config)
        web.navigationDelegate = c
        let hit = expectation(description: "double-click in fifth paragraph")
        c.onAnchor = { _, quote, prefix, suffix, ratio, _, _, speak in
            guard speak else { return }
            XCTAssertTrue(quote.hasPrefix("段落开头。"))
            var loc = mapper.locator(at: 0)
            loc.quote = quote; loc.prefix = prefix; loc.suffix = suffix
            loc.localUTF16 = Int(Double(text.utf16.count) * ratio)
            if let result = mapper.resolve(loc) {
                XCTAssertTrue(result.exact)
                XCTAssertEqual(ReaderParagraphRange.at(result.offset, in: text as NSString)?.location,
                               4 * (line.utf16.count + 1))
            } else { XCTFail("missing locator") }
            hit.fulfill()
        }
        c.update(view: web, file: file, root: root, anchor: nil, spoken: nil, spokenLength: nil, fontScale: 1.35, darkMode: false)
        for _ in 0..<200 { if !web.isLoading && web.url != nil { break }; try await Task.sleep(for: .milliseconds(20)) }
        _ = try await web.evaluateJavaScript("""
        (()=>{const p=document.querySelectorAll('p')[4],r=document.createRange();
        r.setStart(p.firstChild,27);r.setEnd(p.firstChild,28);const b=r.getBoundingClientRect();
        const selection=window.getSelection();selection.removeAllRanges();selection.addRange(r);
        p.dispatchEvent(new MouseEvent('dblclick',{bubbles:true,clientX:b.left+1,clientY:b.top+b.height/2}));})()
        """, in: nil, in: .defaultClient)
        await fulfillment(of: [hit], timeout: 3)
    }

    func testSpeechHighlightsParagraphBetweenBreaksInsideLargeContainer() async throws {
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        web.loadHTMLString("<html><body><div>第一句正文。<br>第二句需要精准高亮。<br>第三句不应染黄。</div></body></html>", baseURL: nil)
        for _ in 0..<100 { if !web.isLoading { break }; try await Task.sleep(for: .milliseconds(20)) }
        _ = try await web.evaluateJavaScript(PublisherAnchorScript.source)
        _ = try await web.evaluateJavaScript("window.__readerAnchor.setSpeech('需要精准高亮。',0.5,'',0,4,1)")
        let text = try await web.evaluateJavaScript("window.__readerAnchor.speechRange()?.toString()") as? String
        XCTAssertEqual(text, "第二句需要精准高亮。")
    }
    func testParagraphHighlightMovesAndClearsOldParagraph() async throws {
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        web.loadHTMLString("<html><body><h1>章节标题</h1><div><p>第一段包含<em>当前词</em>和后半句。</p><p>第二段有下一词与结尾。</p></div></body></html>", baseURL: nil)
        for _ in 0..<100 { if !web.isLoading { break }; try await Task.sleep(for: .milliseconds(20)) }
        _ = try await web.evaluateJavaScript(PublisherAnchorScript.source)
        _ = try await web.evaluateJavaScript("window.__readerAnchor.setSpeech('当前词',0,'',0,3,1)")
        let first = try await web.evaluateJavaScript("window.__readerAnchor.speechRange()?.toString()") as? String
        XCTAssertEqual(first, "第一段包含当前词和后半句。")
        _ = try await web.evaluateJavaScript("window.__readerAnchor.setSpeech('下一词',1,'',0,3,2)")
        let next = try await web.evaluateJavaScript("window.__readerAnchor.speechRange()?.toString()") as? String
        XCTAssertEqual(next, "第二段有下一词与结尾。")
        _ = try await web.evaluateJavaScript("window.__readerAnchor.stopSpeech(3)")
        let remains = try await web.evaluateJavaScript("!!document.getElementById('reader-speech-overlay')") as? Bool
        XCTAssertEqual(remains, false)
    }

    func testDOMQuoteAcrossParagraphWhitespaceMapsExactly() {
        let text = "第一句正文。\n\n第二句需要精准高亮。\n第三句正文。"
        let document = EPUBParser.Document(text: text, headings: [], styles: [], pageBreaks: [],
            spineRanges: [.init(href: "c.xhtml", startUTF16: 0, lengthUTF16: (text as NSString).length)])
        let mapper = ReaderEPUBLocatorMapper(document: document, digest: "test")
        var locator = mapper.locator(at: 0)
        locator.quote = "第一句正文。第二句需要精准高亮。"
        let result = mapper.resolve(locator)
        XCTAssertEqual(result?.exact, true)
        XCTAssertEqual(result?.offset, 0)
    }
    func testRealBookChapterEightWordIsVisibleAndStopClearsHighlight() async throws {
        guard let directory = ProcessInfo.processInfo.environment["READER_EPUB_FIXTURES"] else { throw XCTSkip("请设置 READER_EPUB_FIXTURES") }
        let source = URL(fileURLWithPath: directory).appendingPathComponent("三尸语.epub")
        guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("Real EPUB fixture unavailable") }
        let box = try await Task.detached {
            MacEPUBDocumentBox(document: try MacEPUBFastParser.readDocument(from: source))
        }.value
        let package = try PublisherEPUBPackage.prepare(source)
        let mapper = ReaderEPUBLocatorMapper(document: box.document, digest: "fixture")
        let word = "陈先生在给他的旱烟袋"
        let hit = (box.document.text as NSString).range(of: word)
        guard hit.location != NSNotFound else { return XCTFail("Screenshot text not found in fixture") }
        let locator = mapper.locator(at: hit.location)
        var domLocator = locator
        domLocator.quote = locator.quote.components(separatedBy: .whitespacesAndNewlines).joined()
        XCTAssertEqual(mapper.resolve(domLocator)?.exact, true)
        XCTAssertEqual(mapper.resolve(domLocator)?.offset, hit.location)
        let file = try XCTUnwrap(package.spine.first { $0.path.hasSuffix("/" + locator.spineHref) })
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        web.loadFileURL(file, allowingReadAccessTo: package.root)
        for _ in 0..<200 { if !web.isLoading { break }; try await Task.sleep(for: .milliseconds(20)) }
        _ = try await web.evaluateJavaScript(PublisherAnchorScript.source)
        let encoded = String(data: try JSONSerialization.data(withJSONObject: [locator.quote, locator.prefix]), encoding: .utf8)!
        _ = try await web.evaluateJavaScript("window.__readerAnchor.setSpeech(\(encoded)[0],\(locator.chapterProgress),'',0,\((word as NSString).length),2,\(encoded)[1])")
        let result = try await web.evaluateJavaScript("(()=>{const r=window.__readerAnchor.speechRange(); const b=r.getBoundingClientRect();return {text:r.toString(),top:b.top,bottom:b.bottom}})()") as! [String: Any]
        XCTAssertTrue((result["text"] as? String)?.contains(word) == true)
        XCTAssertGreaterThan((result["text"] as? String)?.count ?? 0, word.count)
        XCTAssertGreaterThanOrEqual((result["bottom"] as? Double) ?? -1, 0)
        XCTAssertLessThan((result["top"] as? Double) ?? 1000, 600)
        _ = try await web.evaluateJavaScript("window.__readerAnchor.stopSpeech(3); window.__readerAnchor.setSpeech(\(encoded)[0],0,'',0,4,1)")
        let remains = try await web.evaluateJavaScript("!!document.getElementById('reader-speech-overlay')") as? Bool
        XCTAssertEqual(remains, false)
    }

    func testInlineWhitespaceAndRepeatedQuotesUseContext() async throws {
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        web.loadHTMLString("<html><body><p>第一段重复词</p><p id='target'>第二段 <em>重复</em><b>词</b></p></body></html>", baseURL: nil)
        for _ in 0..<100 { if !web.isLoading { break }; try await Task.sleep(for: .milliseconds(20)) }
        _ = try await web.evaluateJavaScript(PublisherAnchorScript.source)
        _ = try await web.evaluateJavaScript("window.__readerAnchor.setSpeech('重复词',0,'',0,3,1,'第二段')")
        let value = try await web.evaluateJavaScript("(()=>{const r=window.__readerAnchor.speechRange();return [r.toString(),(r.startContainer.nodeType===1?r.startContainer:r.startContainer.parentElement).closest('p').id]})()") as? [String]
        XCTAssertEqual(value, ["第二段 重复词", "target"])
    }
    func testNormalizedLocatorKeepsUTF16OffsetsAndDisambiguatesRepeatedText() {
        let text = "😀前言\n第一段\n重复词。\n第二段\n重复词。"
        let document = EPUBParser.Document(text: text, headings: [], styles: [], pageBreaks: [],
            spineRanges: [.init(href: "c.xhtml", startUTF16: 0, lengthUTF16: (text as NSString).length)])
        let mapper = ReaderEPUBLocatorMapper(document: document, digest: "test")
        let expected = (text as NSString).range(of: "第二段").location
        var locator = mapper.locator(at: expected)
        locator.quote = "第二段 重复词。"
        XCTAssertEqual(mapper.resolve(locator)?.offset, expected)
        XCTAssertEqual(mapper.resolve(locator)?.exact, true)
    }

}
