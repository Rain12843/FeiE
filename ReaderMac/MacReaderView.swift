import SwiftUI
import PDFKit

/// TXT 和 EPUB 使用同一个有界 TextKit 阅读器：不再为每 4K 字符创建一个 SwiftUI Text。
/// 共享章节、搜索、朗读、字号、滚动/淡入淡出及标题栏布局。
struct MacReaderView: View {
    let book: MacBook
    let url: URL

    var body: some View {
        Group {
            switch book.fileType {
            case "txt", "epub":
                MacEPUBReader(book: book, url: url)
            case "pdf":
                MacPDFReaderScreen(book: book, url: url).id(book.id)
            default:
                ContentUnavailableView("不支持的格式", systemImage: "exclamationmark.triangle")
            }
        }
    }
}

struct MacPDFReader: NSViewRepresentable {
    let bookID: UUID
    let url: URL
    var onReady: ((MacPDFPositionView) -> Void)? = nil
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MacPDFPositionView {
        let view = MacPDFPositionView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        context.coordinator.attach(view)
        context.coordinator.load(bookID: bookID, url: url)
        DispatchQueue.main.async { onReady?(view) }
        return view
    }
    func updateNSView(_ view: MacPDFPositionView, context: Context) {
        context.coordinator.load(bookID: bookID, url: url)
    }
    static func dismantleNSView(_ view: MacPDFPositionView, coordinator: Coordinator) {
        coordinator.savePosition()
        view.onLayout = nil
        NotificationCenter.default.removeObserver(coordinator)
    }

    @MainActor final class Coordinator: NSObject {
        private weak var view: MacPDFPositionView?
        private var bookID: UUID?
        private var source: URL?
        private var pendingPage: Int?
        private var restoring = false

        private var key: String? { bookID.map { "ReaderMac.pdf.page.\($0.uuidString)" } }

        func attach(_ view: MacPDFPositionView) {
            self.view = view
            view.onLayout = { [weak self] in self?.restorePosition() }
            NotificationCenter.default.addObserver(self, selector: #selector(pageChanged),
                name: .PDFViewPageChanged, object: view)
        }

        func load(bookID: UUID, url: URL) {
            guard self.bookID != bookID || source != url, let view else { return }
            savePosition()
            self.bookID = bookID
            source = url
            // Install the restoration guard before assigning the document: PDFKit
            // can emit page-zero notifications during document loading and layout.
            pendingPage = max(0, UserDefaults.standard.integer(forKey: key!))
            view.document = PDFDocument(url: url)
            view.needsLayout = true
        }

        private func restorePosition() {
            guard !restoring, let pendingPage, let view,
                  view.bounds.width > 0, view.bounds.height > 0,
                  let document = view.document, document.pageCount > 0,
                  let page = document.page(at: min(pendingPage, document.pageCount - 1)) else { return }
            restoring = true
            view.go(to: page)
            self.pendingPage = nil
            restoring = false
            savePosition()
        }

        @objc private func pageChanged(_ notification: Notification) { savePosition() }

        func savePosition() {
            guard !restoring, pendingPage == nil, let key,
                  let document = view?.document, let page = view?.currentPage else { return }
            let index = document.index(for: page)
            guard index != NSNotFound, index >= 0, index < document.pageCount else { return }
            UserDefaults.standard.set(index, forKey: key)
        }

        deinit { NotificationCenter.default.removeObserver(self) }
    }
}

/// Restore after PDFKit has laid out the initial viewport, not while it still
/// has a zero-sized frame in makeNSView.
final class MacPDFPositionView: PDFView {
    var onLayout: (() -> Void)?
    override func layout() {
        super.layout()
        onLayout?()
    }
}

/// PDF uses the same title / centered progress / trailing actions arrangement.
struct MacPDFReaderScreen: View {
    let book: MacBook
    let url: URL
    @State private var pdf: PDFView?
    @State private var page = 0
    @State private var count = 0
    @State private var query = ""
    @State private var matches: [PDFSelection] = []
    @State private var matchIndex = 0
    @State private var lastQuery = ""
    @State private var bookmarks: [Int] = []
    @State private var showContents = false
    private var bookmarkKey: String { "ReaderMac.pdf.bookmarks.\(book.id.uuidString)" }

    var body: some View {
        MacPDFReader(bookID: book.id, url: url) { view in
            pdf = view
            refresh()
            bookmarks = UserDefaults.standard.array(forKey: bookmarkKey) as? [Int] ?? []
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged)) { event in
            if let view = event.object as? PDFView, view === pdf { refresh() }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 8) {
                    Text(book.title).font(.system(size: 15, weight: .semibold))
                        .lineLimit(1).frame(maxWidth: 140)
                    Button { showContents.toggle() } label: { Image(systemName: "list.bullet") }
                        .help("目录与书签")
                        .popover(isPresented: $showContents) { contents }
                }
            }
            ToolbarItem(placement: .principal) {
                HStack(spacing: 6) {
                    Text("\(count == 0 ? 0 : page + 1) / \(count)")
                        .monospacedDigit().font(.system(size: 12))
                    Slider(value: Binding(get: { Double(page) }, set: { go(Int($0.rounded())) }),
                           in: 0...Double(max(1, count - 1)))
                        .frame(width: 90).disabled(count < 2)
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { go(page - 1) } label: { Image(systemName: "chevron.left") }
                    .disabled(page <= 0).help("上一页")
                Button { go(page + 1) } label: { Image(systemName: "chevron.right") }
                    .disabled(page + 1 >= count).help("下一页")
                Menu {
                    Button("放大") { pdf?.zoomIn(nil) }
                    Button("缩小") { pdf?.zoomOut(nil) }
                    Button("适合窗口") { pdf?.autoScales = true }
                    Button("实际大小") { pdf?.autoScales = false; pdf?.scaleFactor = 1 }
                    Divider()
                    Button("连续滚动") { pdf?.displayMode = .singlePageContinuous }
                    Button("单页阅读") { pdf?.displayMode = .singlePage }
                } label: { Image(systemName: "textformat.size") }
                .help("缩放与阅读方式")
                Button {
                    if bookmarks.contains(page) { bookmarks.removeAll { $0 == page } }
                    else { bookmarks.append(page); bookmarks.sort() }
                    UserDefaults.standard.set(bookmarks, forKey: bookmarkKey)
                } label: { Image(systemName: bookmarks.contains(page) ? "bookmark.fill" : "bookmark") }
                    .disabled(count == 0).help("切换当前页书签")
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                    TextField("搜索", text: $query).textFieldStyle(.plain)
                        .onSubmit { search() }
                    if !query.isEmpty {
                        Button { query = ""; matches = []; pdf?.highlightedSelections = nil; pdf?.clearSelection() }
                        label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                    }
                }.frame(width: 130)
            }
        }
    }

    private var contents: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("目录与书签").font(.headline)
                if let root = pdf?.document?.outlineRoot {
                    ForEach(0..<root.numberOfChildren, id: \.self) { index in
                        if let item = root.child(at: index) { outline(item) }
                    }
                } else { Text("此 PDF 没有内置目录").foregroundStyle(.secondary) }
                Divider()
                ForEach(bookmarks, id: \.self) { index in
                    Button("书签 · 第 \(index + 1) 页") { go(index); showContents = false }
                }
                if bookmarks.isEmpty { Text("暂无书签").foregroundStyle(.secondary) }
                if !query.isEmpty { Text(matches.isEmpty ? "未找到文本（扫描版 PDF 可能没有文字层）" : "找到 \(matches.count) 处，再按回车查看下一处") }
            }.padding().frame(width: 280, alignment: .leading)
        }.frame(maxHeight: 400)
    }
    private func outline(_ item: PDFOutline) -> AnyView {
        AnyView(VStack(alignment: .leading) {
            Button(item.label ?? "未命名章节") {
                if let destination = item.destination ?? (item.action as? PDFActionGoTo)?.destination {
                    pdf?.go(to: destination)
                }
                showContents = false
            }
            if item.numberOfChildren > 0 {
                ForEach(0..<item.numberOfChildren, id: \.self) { index in
                    if let child = item.child(at: index) { outline(child).padding(.leading, 12) }
                }
            }
        })
    }
    private func refresh() {
        count = pdf?.document?.pageCount ?? 0
        if let document = pdf?.document, let current = pdf?.currentPage {
            let index = document.index(for: current)
            if index != NSNotFound { page = index }
        }
    }
    private func go(_ index: Int) {
        guard index >= 0, index < count, let target = pdf?.document?.page(at: index) else { return }
        pdf?.go(to: target)
        refresh()
    }
    private func search() {
        guard !query.isEmpty else { return }
        let found = pdf?.document?.findString(query, withOptions: [.caseInsensitive]) ?? []
        if query != lastQuery || matches.isEmpty { matchIndex = 0 }
        lastQuery = query
        matches = found
        guard !matches.isEmpty else { showContents = true; return }
        matchIndex %= matches.count
        let selection = matches[matchIndex]
        pdf?.setCurrentSelection(selection, animate: true)
        pdf?.go(to: selection)
        matchIndex += 1
    }
}
