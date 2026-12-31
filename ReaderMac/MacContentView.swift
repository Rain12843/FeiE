
import SwiftUI
import UniformTypeIdentifiers

/// ReaderMac 原生书库主页。
///
/// 功能：
/// - TXT / EPUB / PDF 导入
/// - 大文件后台导入进度
/// - 本地持久化藏书
/// - 最近阅读书籍优先显示
/// - 书籍选择与阅读
/// - 右键移除书籍
/// - 重复文件提示
/// - 导入失败提示
///
/// 依赖：
/// MacBookStore.swift
/// MacReaderView.swift

@MainActor
struct MacContentView: View {

    // MARK: - 书库数据

    @ObservedObject var store: MacBookStore

    // MARK: - 界面状态

    @State private var selectedBookID: UUID?

    @State private var isShowingImporter = false
    @State private var isKeyWindow = false
    @State private var bookPendingDeletion: MacBook?


    @ViewBuilder
    private var operationResultBanner: some View {
        if let result = store.operationResult {
            Label(result.message, systemImage: result.isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: 520, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                .padding(16)
                .allowsHitTesting(false)
                .accessibilityIdentifier("libraryOperationResult")
        }
    }

    // MARK: - 支持的文件格式

    private var supportedFileTypes: [UTType] {
        [
            .plainText,
            .pdf,
            UTType(filenameExtension: "epub")
                ?? UTType(
                    importedAs: "org.idpf.epub-container"
                )
        ]
    }

    // MARK: - 书籍排序

    /// 最近阅读优先；尚未阅读的书籍按导入时间排序。
    private var sortedBooks: [MacBook] {
        store.booksByRecentReading
    }

    // MARK: - 当前选中书籍

    private var selectedBook: MacBook? {
        store.books.first {
            $0.id == selectedBookID
        }
    }

    // MARK: - 主界面

    var body: some View {

        NavigationSplitView {

            librarySidebar()

        } detail: {

            readerDetail()

        }
        .navigationSplitViewStyle(.balanced)
        // macOS 15: 从 SwiftUI 工具栏结构中移除系统窗口标题项目。
        // 不再依赖视图更新后反复设置 NSWindow.titleVisibility，防止“ReaderMac”闪现并推挤工具栏。
        // 自定义书名、章节、居中进度和右侧 AppKit 附件均保留。
        .toolbar(removing: .title)
        .alert("永久删除这本书？", isPresented: Binding(
            get: { bookPendingDeletion != nil },
            set: { if !$0 { bookPendingDeletion = nil } }
        )) {
            Button("永久删除", role: .destructive) {
                if let book = bookPendingDeletion { removeBook(book) }
                bookPendingDeletion = nil
            }
            Button("取消", role: .cancel) { bookPendingDeletion = nil }
        } message: {
            Text("将永久删除《\(bookPendingDeletion?.title ?? "")》的书库文件，无法恢复。")
        }
        .background(MacWindowFocusObserver { active in
            isKeyWindow = active
            if active, !store.books.contains(where: { $0.id == selectedBookID && ["txt", "epub"].contains($0.fileType) }) {
                ReaderMacPlaybackHub.shared.clearFocus()
            }
        })
        .onReceive(NotificationCenter.default.publisher(for: .readerMacImportBooks)) { _ in
            guard isKeyWindow else { return }
            isShowingImporter = true
        }

        // MARK: 导入文件

        .fileImporter(
            isPresented: $isShowingImporter,
            allowedContentTypes: supportedFileTypes,
            allowsMultipleSelection: true
        ) { result in

            handleImportResult(result)

        }

        .overlay(alignment: .top) {
            operationResultBanner
        }

        // MARK: 书籍变化时检查当前选中项

        .onChange(of: selectedBookID) { _, id in
            if let id { store.markAsRead(id) }
        }
        .onChange(of: store.books) { _, newBooks in

            guard let selectedBookID else {
                return
            }

            let stillExists = newBooks.contains {
                $0.id == selectedBookID
            }

            if !stillExists {
                self.selectedBookID = nil
            }

        }
    }

    // MARK: - 左侧书库

    @ViewBuilder
    private func librarySidebar() -> some View {
        // 底栏是独立布局区域，而不是 List 的 safeAreaInset。
        // 用户拖动分隔条时导入按钮不跟随列表滚动、也不会被悬浮栏裁掉。
        VStack(spacing: 0) {
            List(selection: $selectedBookID) {
                ForEach(sortedBooks) { book in
                    libraryBookRow(book)
                        .tag(book.id)
                        .contextMenu {
                            Button(
                                "删除书籍",
                                systemImage: "trash",
                                role: .destructive
                            ) {
                                bookPendingDeletion = book
                            }
                        }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            libraryFooter()

        }
        // 将 List 与导入区放在同一材质表面，取消底栏色块/分割线。
        .background(.regularMaterial)
        .navigationTitle("藏书")
        .navigationSplitViewColumnWidth(min: 210, ideal: 265, max: 385)
    }

    // MARK: - 单本书籍行

    private func libraryBookRow(
        _ book: MacBook
    ) -> some View {

        HStack(spacing: 11) {

            // 文件格式图标

            Image(
                systemName: iconName(
                    for: book.fileType
                )
            )
            .font(.system(size: 22))
            .foregroundStyle(.secondary)
            .frame(
                width: 32,
                height: 42
            )

            // 书籍信息

            VStack(
                alignment: .leading,
                spacing: 5
            ) {

                Text(book.title)
                    .font(
                        .system(
                            size: 13,
                            weight: .medium
                        )
                    )
                    .lineLimit(2)
                    .truncationMode(.tail)

                // 仅显示格式，书籍文件大小不在书库中展示。
                Text(book.fileType.uppercased())
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }

    // MARK: - 格式图标

    private func iconName(
        for fileType: String
    ) -> String {

        switch fileType.lowercased() {

        case "epub":
            return "book.closed.fill"

        case "pdf":
            return "doc.richtext"

        case "txt":
            return "doc.text"

        default:
            return "doc"
        }
    }

    // MARK: - 书库底部状态

    @ViewBuilder
    private func libraryFooter() -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.isImporting {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 7) {
                        ProgressView().controlSize(.small)
                        Text("正在导入…")
                            .font(.system(size: 11))
                        Spacer(minLength: 0)
                        Text("\(Int(store.importProgress * 100))%")
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                    }
                    ProgressView(value: min(1, max(0, store.importProgress)))
                        .progressViewStyle(.linear)
                }
            }

            // 整行按钮随侧边栏宽度伸缩，始终保留标题和点击区域。
            Button {
                isShowingImporter = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "plus")
                    Text("导入")
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity)
                .frame(height: 35)
                .background(
                    Color.blue,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .disabled(store.isImporting)
            .opacity(store.isImporting ? 0.55 : 1)
            .help("导入 TXT、EPUB 或 PDF")

        }
        .padding(.horizontal, 12)
        .padding(.top, 11)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 右侧阅读区域

    @ViewBuilder
    private func readerDetail() -> some View {

        if let book = selectedBook {

            MacReaderView(
                book: book,
                url: store.url(for: book)
            )
            .id(book.id)
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity
            )

        } else {

            emptyLibraryView()

        }
    }

    // MARK: - 未选择书籍时的界面

    private func emptyLibraryView() -> some View {

        ContentUnavailableView {

            Label(
                store.books.isEmpty
                    ? "藏书为空"
                    : "选择一本书",
                systemImage: "books.vertical"
            )

        } description: {

            Text(
                store.books.isEmpty
                    ? "点击侧边栏左下角的蓝色“导入”按钮添加 TXT、EPUB 或 PDF。"
                    : "从左侧藏书列表中选择一本书开始阅读。"
            )

        }
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity
        )
    }

    // MARK: - 处理文件选择结果

    private func handleImportResult(
        _ result: Result<[URL], Error>
    ) {

        switch result {

        case .success(let urls):

            guard !urls.isEmpty else {
                return
            }

            // 权限获取、复制文件、SHA-256 去重
            // 和保存 books.json 都由 MacBookStore 负责。
            //
            // 此处不调用 stopAccessingSecurityScopedResource，
            // 避免在后台复制完成前提前释放权限。

            store.importBooks(from: urls)

        case .failure(let error):

            store.showResult("文件选择失败：\(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - 删除书籍

    private func removeBook(
        _ book: MacBook
    ) {

        // 如果正在阅读被删除的书籍，
        // 先关闭对应阅读页面。

        if selectedBookID == book.id {
            selectedBookID = nil
        }

        store.remove(book)
    }
}
