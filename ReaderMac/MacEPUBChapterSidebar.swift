
import SwiftUI

// MARK: - 章节数据

struct MacEPUBChapter: Identifiable, Equatable {
    let id: Int
    let title: String
    let offset: Int
    let level: Int

    init(id: Int, title: String, offset: Int, level: Int = 1) {
        self.id = id
        self.title = title
        self.offset = offset
        self.level = level
    }
}

/// Fixed-height reusable native rows avoid measuring every preceding chapter
/// when opening a long directory near the end of a book.
struct MacChapterTable: NSViewRepresentable {
    let chapters: [MacEPUBChapter]
    let activeChapterID: Int?
    let isPresented: Bool
    let onSelect: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> MacChapterScrollView {
        let scroll = MacChapterScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let table = NSTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("chapter"))
        column.width = 240
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 46
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        // Current reading chapter is independent of keyboard/window focus.
        // Avoid AppKit replacing its blue title with inactive selection colors.
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.action = #selector(Coordinator.activate(_:))
        scroll.documentView = table
        context.coordinator.table = table
        scroll.onLayout = { [weak coordinator = context.coordinator] in coordinator?.revealPendingChapter() }
        return scroll
    }
    func updateNSView(_ scroll: MacChapterScrollView, context: Context) {
        context.coordinator.update(self)
        scroll.needsLayout = true
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        weak var table: NSTableView?
        private var chapters: [MacEPUBChapter] = []
        private var active: Int?
        private var presented = false
        private var pendingRow: Int?
        private var onSelect: (Int) -> Void = { _ in }

        func update(_ owner: MacChapterTable) {
            let changed = chapters != owner.chapters
            let reveal = owner.isPresented && (changed || !presented || active != owner.activeChapterID)
            chapters = owner.chapters
            active = owner.activeChapterID
            presented = owner.isPresented
            onSelect = owner.onSelect
            if changed { table?.reloadData() }
            if let row = chapters.firstIndex(where: { $0.id == active }) {
                table?.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                if reveal { pendingRow = row }
            } else {
                table?.deselectAll(nil)
                pendingRow = nil
            }
            table?.enumerateAvailableRowViews { _, row in
                guard self.chapters.indices.contains(row),
                      let cell = self.table?.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView else { return }
                self.applyCurrentChapterStyle(cell, chapter: self.chapters[row])
            }
        }
        func revealPendingChapter() {
            guard presented, let row = pendingRow, let table,
                  let scroll = table.enclosingScrollView,
                  scroll.contentView.bounds.height > 0 else { return }
            pendingRow = nil
            let rect = table.rect(ofRow: row)
            let height = scroll.contentView.bounds.height
            let bottom = table.rect(ofRow: max(0, chapters.count - 1)).maxY
            let y = min(max(0, rect.midY - height / 2), max(0, bottom - height))
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        func numberOfRows(in tableView: NSTableView) -> Int { chapters.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let identifier = NSUserInterfaceItemIdentifier("chapterCell")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView) ?? makeCell(identifier)
            let chapter = chapters[row]
            cell.textField?.stringValue = chapter.title
            cell.textField?.font = .systemFont(ofSize: chapter.level == 0 ? 13.5 : 12.5,
                                              weight: chapter.level == 0 ? .semibold : .regular)
            applyCurrentChapterStyle(cell, chapter: chapter)
            cell.constraints.first(where: { $0.identifier == "chapterIndent" })?.constant = chapter.level == 0 ? 12 : 21
            cell.toolTip = chapter.title
            return cell
        }
        private func applyCurrentChapterStyle(_ cell: NSTableCellView, chapter: MacEPUBChapter) {
            let current = chapter.id == active
            cell.textField?.textColor = current ? .systemBlue : .labelColor
            cell.imageView?.contentTintColor = current ? .systemBlue : .secondaryLabelColor
            cell.imageView?.image = NSImage(systemSymbolName: current ? "book.fill" : "book", accessibilityDescription: nil)
        }
        private func makeCell(_ identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = identifier
            let icon = NSImageView()
            let label = NSTextField(wrappingLabelWithString: "")
            // Wrapping labels are selectable by default and consume mouseDown.
            // Let the table handle clicks anywhere on the chapter title.
            label.isSelectable = false
            label.isEditable = false
            label.maximumNumberOfLines = 2
            label.lineBreakMode = .byTruncatingTail
            for view in [icon, label] { view.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(view) }
            cell.imageView = icon; cell.textField = label
            let indent = icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12)
            indent.identifier = "chapterIndent"
            NSLayoutConstraint.activate([
                indent,
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 18), icon.heightAnchor.constraint(equalToConstant: 18),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 9),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }
        @objc func activate(_ sender: NSTableView) {
            guard chapters.indices.contains(sender.selectedRow) else { return }
            onSelect(chapters[sender.selectedRow].offset)
        }
    }
}

final class MacChapterScrollView: NSScrollView {
    var onLayout: (() -> Void)?
    override func layout() { super.layout(); onLayout?() }
}

// MARK: - macOS EPUB 目录侧边栏

struct MacEPUBChapterSidebar: View, Equatable {

    let bookID: UUID
    let revision: UUID
    let chapters: [MacEPUBChapter]
    let activeChapterID: Int?
    var isPresented: Bool = true
    let onSelect: (Int) -> Void

    @State private var filterText = ""

    // MARK: - Equatable

    // 阅读进度百分比变化时，不必刷新整个目录。
    // 换书、章节数据变化或当前章节变化时才更新。
    static func == (
        lhs: MacEPUBChapterSidebar,
        rhs: MacEPUBChapterSidebar
    ) -> Bool {

        return lhs.bookID == rhs.bookID
            && lhs.revision == rhs.revision
            && lhs.activeChapterID == rhs.activeChapterID
            && lhs.isPresented == rhs.isPresented
    }

    // MARK: - 章节筛选

    private var filteredChapters: [MacEPUBChapter] {

        let query = filterText.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !query.isEmpty else {
            return chapters
        }

        return chapters.filter { chapter in
            chapter.title.localizedCaseInsensitiveContains(
                query
            )
        }
    }

    // MARK: - 主界面

    var body: some View {

        VStack(spacing: 0) {

            // 顶部标题
            HStack {

                Text("目录")
                    .font(
                        .system(
                            size: 16,
                            weight: .semibold
                        )
                    )

                Spacer()

                Text("\(chapters.count) 项")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 10)

            // 章节搜索
            TextField(
                "筛选章节",
                text: $filterText
            )
            .textFieldStyle(.roundedBorder)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            Divider()

            // 章节列表
            if filteredChapters.isEmpty {

                ContentUnavailableView(
                    "没有匹配的章节",
                    systemImage: "text.magnifyingglass"
                )
                .frame(
                    maxWidth: .infinity,
                    maxHeight: .infinity
                )

            } else {

                MacChapterTable(chapters: filteredChapters, activeChapterID: activeChapterID,
                    isPresented: isPresented, onSelect: onSelect)

            }
        }
        .onChange(of: isPresented) { _, presented in
            if presented { filterText = "" }
        }
        .frame(width: 260)
        .frame(maxHeight: .infinity)
        .background(.regularMaterial)
        .overlay(alignment: .trailing) {

            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1)

        }
    }

}
