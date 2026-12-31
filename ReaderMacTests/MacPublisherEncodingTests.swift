import XCTest
import WebKit
@testable import ReaderMac

@MainActor final class MacPublisherEncodingTests: XCTestCase {
    func testXMLOnlyHTMLKeepsChineseAfterPublisherPreparation() async throws {
        try await verifyHTML("<?xml version='1.0' encoding='UTF-8'?><html><head><title>测试</title></head><body><p>中文测试，栩栩若生。</p></body></html>", encoding: .utf8)
    }

    func testLegacyMetadataMissingHeadAndLongPreamble() async throws {
        let body = "<body><p>中文测试，栩栩若生。</p></body>"
        let variants: [(String, String.Encoding)] = [
            ("<html>" + body + "</html>", .utf8),
            ("<html><head><meta http-equiv='Content-Type' content='text/html; charset=utf-16'></head>" + body + "</html>", .utf16),
            ("<html><head><meta charset='gb18030'></head>" + body + "</html>", .utf8),
            ("<!--" + String(repeating: "publisher notes ", count: 200) + "--><html><head></head>" + body + "</html>", .utf8)
        ]
        for (html, encoding) in variants { try await verifyHTML(html, encoding: encoding) }
    }

    private func verifyHTML(_ html: String, encoding: String.Encoding) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("<package><manifest><item id='c' href='chapter.html'/></manifest><spine><itemref idref='c'/></spine></package>".utf8).write(to: root.appendingPathComponent("book.opf"))
        try XCTUnwrap(html.data(using: encoding)).write(to: root.appendingPathComponent("chapter.html"))
        let source = root.appendingPathComponent("book.epub")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = root
        zip.arguments = ["-q", source.path, "book.opf", "chapter.html"]
        try zip.run(); zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        let package = try PublisherEPUBPackage.prepare(source)
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        web.loadFileURL(try XCTUnwrap(package.spine.first), allowingReadAccessTo: package.root)
        for _ in 0..<250 {
            if !web.isLoading { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let charset = try await web.evaluateJavaScript("document.characterSet") as? String
        let text = try await web.evaluateJavaScript("document.body.innerText") as? String
        XCTAssertEqual(charset, "UTF-8")
        XCTAssertTrue(text?.contains("中文测试，栩栩若生。") == true)
    }

    func testRealBookHTMLDisplaysOriginalChinese() async throws {
        guard let directory = ProcessInfo.processInfo.environment["READER_EPUB_FIXTURES"] else { throw XCTSkip("请设置 READER_EPUB_FIXTURES") }
        let source = URL(fileURLWithPath: directory).appendingPathComponent("栩栩若生.epub")
        guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("Local EPUB unavailable") }
        let package = try PublisherEPUBPackage.prepare(source)
        let file = try XCTUnwrap(package.spine.first { url in
            (try? String(contentsOf: url, encoding: .utf8).contains("<p>")) == true
        })
        let html = try String(contentsOf: file, encoding: .utf8)
        let pattern = try NSRegularExpression(pattern: "<p>([^<]{4,})</p>")
        let match = try XCTUnwrap(pattern.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)))
        let expected = (html as NSString).substring(with: match.range(at: 1))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        web.loadFileURL(file, allowingReadAccessTo: package.root)
        for _ in 0..<250 {
            if !web.isLoading { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let charset = try await web.evaluateJavaScript("document.characterSet") as? String
        let text = try await web.evaluateJavaScript("document.body.innerText") as? String
        XCTAssertEqual(charset, "UTF-8")
        XCTAssertTrue(text?.contains(expected) == true, "WebKit must display the original Chinese paragraph")
    }
}
