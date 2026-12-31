import XCTest
import AppKit
import SwiftUI
@testable import ReaderMac

@MainActor final class MacChapterSidebarTests: XCTestCase {
    final class Model: ObservableObject {
        @Published var shown = false
        @Published var active: Int? = 150
        var selected: Int?
        let book = UUID(), revision = UUID()
    }
    struct Host: View {
        @ObservedObject var model: Model
        var body: some View {
            MacEPUBChapterSidebar(bookID: model.book, revision: model.revision,
                chapters: (0..<200).map { .init(id: $0, title: "第\($0)章", offset: $0 * 100) },
                activeChapterID: model.active, isPresented: model.shown, onSelect: { model.selected = $0 })
                .equatable()
        }
    }
    func testLargeDirectoryOpeningHasBoundedLatency() async throws {
        let chapters = (0..<6000).map { MacEPUBChapter(id: $0, title: "第\($0)章 长目录测试标题", offset: $0 * 100) }
        let started = ProcessInfo.processInfo.systemUptime
        let host = NSHostingView(rootView: MacEPUBChapterSidebar(bookID: UUID(), revision: UUID(),
            chapters: chapters, activeChapterID: 5500, onSelect: { _ in }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        print("[ChapterSidebar] 6000 rows opening seconds=\(elapsed)")
        func tables(_ view: NSView) -> [NSTableView] {
            (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables)
        }
        let table = try XCTUnwrap(tables(host).first)
        XCTAssertTrue(NSLocationInRange(5500, table.rows(in: table.visibleRect)))
        var materialized = 0
        table.enumerateAvailableRowViews { _, _ in materialized += 1 }
        XCTAssertLessThan(materialized, 40, "Only viewport rows should be materialized")
        XCTAssertLessThan(elapsed, 1.0, "Opening a long directory must not block the UI for a second")
    }
    func testOpeningAndReopeningRevealsCurrentChapter() async throws {
        let model = Model()
        let host = NSHostingView(rootView: Host(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 260,height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        try await Task.sleep(for: .milliseconds(250))
        model.shown = true
        try await Task.sleep(for: .milliseconds(400))
        let scroll = try XCTUnwrap(scrollViews(host).first)
        let first = scroll.contentView.bounds.origin.y
        XCTAssertGreaterThan(first, 1000, "Opening must scroll beyond first chapters")
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        let search = try XCTUnwrap(fields(host).first { $0.placeholderString == "筛选章节" })
        search.stringValue = "第150章"
        search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
        try await Task.sleep(for: .milliseconds(100))
        let filtered = try XCTUnwrap(scroll.documentView as? NSTableView)
        XCTAssertEqual(filtered.numberOfRows, 1)
        let cell = try XCTUnwrap(filtered.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView)
        let title = try XCTUnwrap(cell.textField)
        XCTAssertFalse(title.isSelectable, "Chapter titles must pass mouse clicks to the table, not begin text selection")
        XCTAssertFalse(title.isEditable)
        XCTAssertEqual(title.textColor, NSColor.systemBlue)

        filtered.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        NSApp.sendAction(try XCTUnwrap(filtered.action), to: filtered.target, from: filtered)
        XCTAssertEqual(model.selected, 15000)
        model.shown = false; model.active = 20
        try await Task.sleep(for: .milliseconds(100))
        model.shown = true
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertLessThan(scroll.contentView.bounds.origin.y, first - 1000)
        if let table = scroll.documentView as? NSTableView {
            XCTAssertEqual(table.numberOfRows, 200, "Reopening clears the filter")
            XCTAssertTrue(NSLocationInRange(20, table.rows(in: table.visibleRect)))
        }
    }
}
