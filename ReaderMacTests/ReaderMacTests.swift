import AppKit
import XCTest
import CryptoKit
@preconcurrency @testable import ReaderMac

@MainActor
final class ReaderMacTests: XCTestCase {
    @MainActor
    final class Harness {
        let coordinator = MacEPUBTextView.Coordinator()
        let scroll = MacEPUBModeScrollView(frame: NSRect(x: 0, y: 0, width: 700, height: 600))
        let editor = NSTextView(usingTextLayoutManager: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        var reports: [Int] = []
        init(mode: MacEPUBReadingMode = .scroll) {
            let text = (0..<5000).map { "第\($0)段：这是用于检查阅读位置的中文正文，每一行都有稳定的字符坐标。\n" }.joined()
            let document = EPUBParser.Document(text: text, headings: [], styles: [], pageBreaks: [])
            editor.isEditable = false
            editor.isVerticallyResizable = true
            editor.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
            editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            editor.textContainerInset = NSSize(width: 28, height: 34)
            editor.textContainer?.containerSize = NSSize(width: 644, height: CGFloat.greatestFiniteMagnitude)
            editor.textContainer?.widthTracksTextView = true
            scroll.documentView = editor
            scroll.readingMode = mode
            window.contentView = scroll
            window.orderFront(nil)
            scroll.layoutSubtreeIfNeeded()
            coordinator.textView = editor
            coordinator.scrollView = scroll
            editor.delegate = coordinator
            scroll.onViewportWidthChange = { [weak coordinator] in coordinator?.handleViewportWidthChange() }
            scroll.onUserScroll = { [weak coordinator] in coordinator?.noteUserScroll() }
            scroll.contentView.postsBoundsChangedNotifications = true
            coordinator.observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                object: scroll.contentView, queue: .main) { [weak coordinator] _ in coordinator?.capturePosition() }
            coordinator.fullText = text as NSString
            coordinator.owner = MacEPUBTextView(document: document, bookID: UUID(), fontSize: 18, typeface: .system, darkMode: false, jump: nil, readingMode: mode, pageCommand: nil, speechRange: nil, onSpeechStart: { _ in }, onReadingPosition: { [weak self] in self?.reports.append($0) })
        }
        func settle() async throws { try await Task.sleep(for: .milliseconds(350)) }
        func dispose() { MacEPUBTextView.dismantleNSView(scroll, coordinator: coordinator); window.orderOut(nil) }
    }

    func testDoubleClickStartsAtFullParagraphAcrossWindowBoundary() async throws {
        let harness = Harness()
        defer { harness.dispose() }
        let source = "上一段。\n😀目标段落的后半句。\n下一段。" as NSString
        let target = source.range(of: "😀").location
        let window = source.range(of: "后半句")
        let coordinator = harness.coordinator
        coordinator.fullText = source
        coordinator.windowRange = window
        let started = expectation(description: "read from paragraph start")
        coordinator.owner = MacEPUBTextView(document: .init(text: source as String, headings: [], styles: [], pageBreaks: []),
            bookID: UUID(), fontSize: 18, typeface: .system, darkMode: false, jump: nil, readingMode: .scroll,
            pageCommand: nil, speechRange: nil, onSpeechStart: { offset in
                XCTAssertEqual(offset, target); started.fulfill()
            }, onReadingPosition: { _ in })
        coordinator.startReadingAtLocalOffset(1, paragraph: true)
        await fulfillment(of: [started], timeout: 2)
    }

    func testRepeatedWindowRestorationKeepsChapter() async throws {
        let h = Harness()
        defer { h.dispose() }
        h.coordinator.reloadWindow(around: 85000)
        try await h.settle()
        let initial = try XCTUnwrap(h.coordinator.snapshotViewport())
        XCTAssertLessThan(abs(initial.globalOffset - 85000), 100)
        for _ in 0..<6 {
            let anchor = try XCTUnwrap(h.coordinator.snapshotViewport())
            h.coordinator.reloadWindow(around: anchor.globalOffset, viewportY: anchor.yWithinViewport)
            try await h.settle()
        }
        let final = try XCTUnwrap(h.coordinator.snapshotViewport())
        XCTAssertLessThan(abs(final.globalOffset - initial.globalOffset), 50)
    }

    func testFadeMovesOneScreenWithoutChapterJump() async throws {
        let h = Harness(mode: .fade)
        defer { h.dispose() }
        h.coordinator.reloadWindow(around: 85000)
        try await h.settle()
        let start = try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset
        for _ in 0..<5 {
            let before = try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset
            h.coordinator.turnPage(1)
            try await h.settle()
            let after = try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset
            XCTAssertGreaterThan(after, before)
            XCTAssertLessThan(after - before, 1600)
        }
        XCTAssertGreaterThan(try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset, start)
    }
    func testChapterJumpSupersedesPendingResizeRestore() async throws {
        let h = Harness()
        defer { h.dispose() }
        h.coordinator.reloadWindow(around: 85000)
        try await h.settle()
        h.coordinator.handleViewportWidthChange()
        h.coordinator.goTo(125000)
        try await h.settle()
        let actual = try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset
        XCTAssertLessThan(abs(actual - 125000), 100, "旧宽度恢复不能跳回上一章")
    }

    func testScrollSamplingAcrossVariableParagraphs() async throws {
        let h = Harness()
        defer { h.dispose() }
        let text = (0..<2500).map { i in String(repeating: "中文排版与章节定位，", count: i % 30 + 1) + "\n" }.joined()
        let doc = EPUBParser.Document(text: text, headings: [], styles: [], pageBreaks: [])
        h.coordinator.fullText = text as NSString
        h.coordinator.owner = MacEPUBTextView(document: doc, bookID: UUID(), fontSize: 18, typeface: .system, darkMode: false, jump: nil, readingMode: .scroll, pageCommand: nil, speechRange: nil, onSpeechStart: { _ in }, onReadingPosition: { _ in })
        h.coordinator.reloadWindow(around: 85000)
        try await h.settle()
        var previous = try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset
        XCTAssertLessThan(abs(previous - 85000), 100)
        for _ in 0..<30 {
            h.coordinator.noteUserScroll()
            let clip = h.scroll.contentView
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + 100))
            h.scroll.reflectScrolledClipView(clip)
            h.coordinator.capturePosition()
            try await Task.sleep(for: .milliseconds(20))
            let current = try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset
            XCTAssertGreaterThanOrEqual(current, previous)
            XCTAssertLessThan(current - previous, 800)
            previous = current
        }
    }

    func testChapterJumpCancelsFadeInFlight() async throws {
        let h = Harness(mode: .fade)
        defer { h.dispose() }
        h.coordinator.reloadWindow(around: 85000)
        try await h.settle()
        h.coordinator.turnPage(1)
        h.coordinator.goTo(125000)
        try await h.settle()
        XCTAssertLessThan(abs(try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset - 125000), 100)
    }

    func testLayoutWindowStartsAtParagraphBoundary() async throws {
        let h = Harness()
        defer { h.dispose() }
        h.coordinator.reloadWindow(around: 85000)
        try await h.settle()
        let start = h.coordinator.windowRange.location
        XCTAssertEqual(h.coordinator.fullText?.character(at: start - 1), 10,
                       "换窗不能从半个段落起排，否则首行缩进与换行发生漂移")
    }

    func testPublisherTypographyAndInternalLink() async throws {
        let h = Harness()
        defer { h.dispose() }
        let prefix = "第一部\n部名\n侧签\n第一章\n章名\n卷简介\n目录链接\n"
        let text = prefix + String(repeating: "这是正常段落，用于检查首行缩进与链接跳转。\n", count: 500)
        let kinds = ["partTitle", "partName", "chapterBadge", "chapterNumber", "chapterName", "introduction", "link"]
        var at = 0
        let styles = zip(prefix.split(separator: "\n"), kinds).map { line, kind in
            defer { at += line.utf16.count + 1 }
            return EPUBParser.StyleRange(offset: at, length: line.utf16.count, kind: kind, destination: kind == "link" ? 5000 : nil)
        }
        let doc = EPUBParser.Document(text: text, headings: [], styles: styles, pageBreaks: [])
        h.coordinator.fullText = text as NSString
        h.coordinator.prepareStyles(styles)
        h.coordinator.owner = MacEPUBTextView(document: doc, bookID: UUID(), fontSize: 18, typeface: .system, darkMode: false, jump: nil, readingMode: .scroll, pageCommand: nil, speechRange: nil, onSpeechStart: { _ in }, onReadingPosition: { [weak h] in h?.reports.append($0) })
        h.coordinator.reloadWindow(around: 0)
        try await h.settle()
        let storage = try XCTUnwrap(h.editor.textStorage)
        let badge = try XCTUnwrap(storage.attribute(.font, at: styles[2].offset, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(badge.pointSize, 12.6, accuracy: 0.1)
        let paragraph = try XCTUnwrap(storage.attribute(.paragraphStyle, at: prefix.utf16.count, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(paragraph.firstLineHeadIndent, 36)
        let link = try XCTUnwrap(storage.attribute(.link, at: styles[6].offset, effectiveRange: nil))
        XCTAssertTrue(h.coordinator.textView(h.editor, clickedOnLink: link, at: styles[6].offset))
        try await h.settle()
        XCTAssertLessThan(abs(try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset - 5000), 100)
        XCTAssertLessThan(abs(try XCTUnwrap(h.reports.last) - 5000), 100)
    }

    func testRetiredRendererCannotRestoreOrPublish() async throws {
        let h = Harness()
        h.coordinator.reloadWindow(around: 85000)
        h.dispose()
        try await h.settle()
        XCTAssertTrue(h.reports.isEmpty)
    }

    func testRealEPUBParityAndRendering() async throws {
        guard let directory = ProcessInfo.processInfo.environment["READER_EPUB_FIXTURES"] else { throw XCTSkip("请设置 READER_EPUB_FIXTURES") }
        for name in ["茅山后裔", "诡秘之主"] {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(name + ".epub")
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw XCTSkip("设置 READER_EPUB_FIXTURES 为包含两本原始 EPUB 的目录")
            }
            let box = try await Task.detached {
                let start = Date()
                let mac = try MacEPUBFastParser.readDocument(from: url)
                let macTime = Date().timeIntervalSince(start)
                let ios = try EPUBParser.readDocument(from: url)
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                XCTAssertEqual(SHA256.hash(data: try encoder.encode(mac)), SHA256.hash(data: try encoder.encode(ios)),
                               "两端正文、标题、链接目标和章节断点必须完全一致")
                print("EPUB验证 \(name): UTF16=\(mac.text.utf16.count), 标题=\(mac.headings.count), 样式=\(mac.styles.count), Mac解析=\(macTime)s")
                return MacEPUBDocumentBox(document: mac)
            }.value
            let doc = box.document
            let h = Harness()
            defer { h.dispose() }
            h.coordinator.fullText = doc.text as NSString
            h.coordinator.prepareStyles(doc.styles)
            h.coordinator.owner = MacEPUBTextView(document: doc, bookID: UUID(), fontSize: 18, typeface: .songti, darkMode: false, jump: nil, readingMode: .scroll, pageCommand: nil, speechRange: nil, onSpeechStart: { _ in }, onReadingPosition: { _ in })
            let role = name == "诡秘之主" ? "chapterBadge" : "introduction"
            let focus = try XCTUnwrap(doc.styles.first { $0.kind == role }).offset
            h.coordinator.reloadWindow(around: max(0, focus - (name == "茅山后裔" ? 12 : 0)))
            try await h.settle()
            let actual = try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset
            XCTAssertLessThan(abs(actual - focus), 100)
            let image = try XCTUnwrap(h.scroll.bitmapImageRepForCachingDisplay(in: h.scroll.bounds))
            h.scroll.cacheDisplay(in: h.scroll.bounds, to: image)
            let attachment = XCTAttachment(data: try XCTUnwrap(image.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
            attachment.name = name + "-macOS排版"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testModeSwitchDuringRestoreFinishesAtRequestedChapter() async throws {
        let h = Harness()
        defer { h.dispose() }
        h.coordinator.reloadWindow(around: 85000)
        h.scroll.readingMode = .fade
        h.coordinator.readingModeDidChange()
        try await h.settle()
        XCTAssertFalse(h.coordinator.restoring)
        XCTAssertLessThan(abs(try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset - 85000), 100)
        for _ in 0..<8 {
            let before = try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset
            h.scroll.readingMode = h.scroll.readingMode == .scroll ? .fade : .scroll
            h.coordinator.readingModeDidChange()
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(h.coordinator.snapshotViewport()?.globalOffset, before)
        }
    }

    func testResizePreservesCurrentChapter() async throws {
        let h = Harness()
        defer { h.dispose() }
        h.coordinator.reloadWindow(around: 85000)
        try await h.settle()
        let start = try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset
        for width in [900.0, 500.0, 750.0] {
            h.window.setContentSize(NSSize(width: width, height: 600))
            h.scroll.layoutSubtreeIfNeeded()
            try await h.settle()
            XCTAssertLessThan(abs(try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset - start), 100)
        }
    }

    func testScrollWorkRemainsBounded() async throws {
        let h = Harness()
        defer { h.dispose() }
        h.coordinator.reloadWindow(around: 85000)
        try await h.settle()
        var samples: [Double] = []
        for _ in 0..<60 {
            let start = ProcessInfo.processInfo.systemUptime
            h.coordinator.noteUserScroll()
            let clip = h.scroll.contentView
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + 30))
            h.scroll.reflectScrolledClipView(clip)
            h.coordinator.capturePosition()
            samples.append(ProcessInfo.processInfo.systemUptime - start)
            try await Task.sleep(for: .milliseconds(17))
        }
        let p95 = samples.sorted()[56]
        print("滚动主线程操作 P95=\(p95 * 1000)ms, 文本窗口=\(h.coordinator.windowRange.length)")
        XCTAssertLessThan(h.coordinator.windowRange.length, 50000)
        // 性能记录用于比较，不用硬件依赖的帧率阈值制造不稳定测试。
        XCTAssertEqual(samples.count, 60)
    }

    func testFadeCrossesBothWindowBoundariesWithoutSkipping() async throws {
        let h = Harness(mode: .fade)
        defer { h.dispose() }
        for direction in [1, -1] {
            h.coordinator.reloadWindow(around: 85000)
            try await h.settle()
            let range = h.coordinator.windowRange
            let clip = h.scroll.contentView
            clip.scroll(to: NSPoint(x: 0, y: direction > 0 ? max(0, h.editor.bounds.height - clip.bounds.height) : 0))
            h.scroll.reflectScrolledClipView(clip)
            try await h.settle()
            let before = try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset
            h.coordinator.turnPage(direction)
            try await h.settle()
            let after = try XCTUnwrap(h.coordinator.snapshotViewport()).globalOffset
            XCTAssertNotEqual(h.coordinator.windowRange.location, range.location)
            XCTAssertGreaterThan((after - before) * direction, 0)
            XCTAssertLessThan(abs(after - before), 1600)
        }
    }

}
