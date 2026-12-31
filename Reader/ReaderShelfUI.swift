import SwiftUI
import Combine
import AVFoundation
import MicrosoftCognitiveServicesSpeech
import UniformTypeIdentifiers
import PDFKit
import CoreText
import CryptoKit
import Security

enum ReaderMenuPalette {
    // 浅色模式使用更明确的中性灰，避免功能卡片与白色页面融在一起。
    // 深色模式保持原有底色，避免改变现有夜间阅读观感。
    static let card = UIColor { traits in
        if traits.userInterfaceStyle == .dark {
            return UIColor(red: 0.19, green: 0.20, blue: 0.22, alpha: 1)
        }
        return UIColor(red: 0.85, green: 0.865, blue: 0.89, alpha: 1)
    }

    // 卡片描边只在浅色模式增强；深色卡片沿用原先无描边的外观。
    static let border = UIColor { traits in
        if traits.userInterfaceStyle == .dark { return .clear }
        return UIColor(red: 0.62, green: 0.65, blue: 0.70, alpha: 1)
    }

    // 右上角圆形功能按钮保留深色模式原有的轻描边，浅色模式提高可见度。
    static let buttonBorder = UIColor { traits in
        if traits.userInterfaceStyle == .dark {
            return UIColor.white.withAlphaComponent(0.10)
        }
        return UIColor(red: 0.62, green: 0.65, blue: 0.70, alpha: 1)
    }

    // 浅色模式略加强投影，深色模式维持原有阴影强度。
    static let shadow = UIColor { traits in
        UIColor.black.withAlphaComponent(traits.userInterfaceStyle == .dark ? 0.09 : 0.14)
    }
}

// MARK: - 仿参考视频的弹出手感：子卡片依次淡入、轻微位移和缩放。
// 无外围材质底板、无锚点箭头；保留系统减弱动态效果支持。
struct ReaderMenuCardReveal: ViewModifier {
    let visible: Bool
    let index: Int
    let upward: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(visible ? 1 : 0)
            .scaleEffect(visible || reduceMotion ? 1 : 0.91,
                         anchor: upward ? .bottomTrailing : .topTrailing)
            .offset(y: visible || reduceMotion ? 0 : (upward ? 9 : -9))
            .animation(reduceMotion ? .easeOut(duration: 0.16) :
                       .spring(response: 0.33, dampingFraction: 0.84)
                           .delay(visible ? Double(index) * 0.037 : 0),
                       value: visible)
    }
}

// 先装载全部卡片，再在下一次主线程循环依次展开，避免在首次绘制时跳过动画。
struct ReaderMenuRevealHost<Content: View>: View {
    let content: (Bool) -> Content
    @State private var revealed = false

    init(@ViewBuilder content: @escaping (Bool) -> Content) {
        self.content = content
    }

    var body: some View {
        content(revealed)
            .onAppear {
                DispatchQueue.main.async { revealed = true }
            }
            .onDisappear { revealed = false }
    }
}

// 首页标题在滚动时收起，仍使用轻量 PreferenceKey 测量。
private struct ShelfTitleBottomKey: PreferenceKey {
    static let defaultValue: CGFloat = .greatestFiniteMagnitude
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private enum HomeShelfLayout: String { case list, grid }
enum HomeShelfSort: String, CaseIterable {
    case recent, title, newlyAdded, manual

    func sorted(_ books: [BookItem], manualOrder: [UUID], lastOpened: (BookItem) -> TimeInterval) -> [BookItem] {
        let ranks = Dictionary(manualOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        return books.sorted { left, right in
            switch self {
            case .manual:
                let l = ranks[left.id] ?? Int.max, r = ranks[right.id] ?? Int.max
                if l != r { return l < r }
            case .recent:
                let l = lastOpened(left), r = lastOpened(right)
                if l != r { return l > r }
            case .newlyAdded:
                if left.createdAt != right.createdAt { return left.createdAt > right.createdAt }
            case .title: break
            }
            let order = left.title.localizedStandardCompare(right.title)
            if order != .orderedSame { return order == .orderedAscending }
            return left.id.uuidString < right.id.uuidString
        }
    }

    var displayName: String {
        switch self {
        case .recent: return "最近阅读"
        case .title: return "书名"
        case .newlyAdded: return "新添"
        case .manual: return "手动"
        }
    }
}

private enum ShelfPendingDeletion {
    case single(BookItem)
    case multiple(Set<UUID>)
}

// 菜单显示由系统 Menu 统一管理；此状态只负责互斥地提交模态操作。
// 使用书籍 ID 而非持有旧视图中的 BookItem，避免书架更新后操作已移除的书籍。
private enum ShelfQueuedMenuAction: Equatable {
    case importBook
    case toggleFinished(UUID)
    case rename(UUID)
    case remove(UUID)
}

private struct ShelfBookFramesKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Only the book with an active narration session exposes transport controls.
/// Observing SpeechManager directly keeps the badge responsive without refreshing
/// the entire shelf for every speech-engine state change.
private struct ShelfCoverPlaybackControl: View {
    @ObservedObject var speech: SpeechManager
    let bookTitle: String
    let togglePlayback: () -> Void

    var body: some View {
        if speech.isActive {
            Button(action: togglePlayback) {
                Image(systemName: speech.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 34, weight: .black))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.95), radius: 3, y: 1)
                    .frame(width: 52, height: 56)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(speech.isPaused ? "继续朗读：\(bookTitle)" : "暂停朗读：\(bookTitle)")
            .accessibilityHint("双击切换当前书籍的朗读状态")
        }
    }
}

// MARK: - 藏书首页
struct ContentView: View {
    @ObservedObject var store: BookStore
    @State private var importing = false
    @State private var importBusy = false
    @State private var showingTrash = false
    @State private var trashPendingPurge: LibraryRecoveryManager.TrashEntry<BookItem>?
    @State private var renaming = false
    @State private var renameValue = ""
    @State private var authorValue = ""
    @State private var countryValue = ""
    @State private var selectedBook: BookItem?
    @State private var errorMessage = ""
    @State private var alertTitle = "操作失败"
    @State private var showingError = false
    @State private var pendingDeletion: ShelfPendingDeletion?
    @State private var selectingBooks = false
    @State private var checkedBooks: Set<UUID> = []
    @State private var draggingBookID: UUID? = nil
    @GestureState private var shelfDragGestureActive = false
    @State private var shelfBookFrames: [UUID: CGRect] = [:]
    @State private var dragFrame: CGRect = .zero
    @State private var dragPoint: CGPoint = .zero
    @State private var lastDragTarget: UUID?
    @State private var queuedMenuAction: ShelfQueuedMenuAction?
    @State private var shelfTitleCollapsed = false
    @AppStorage("Reader.shelfLayout") private var shelfLayoutRaw = HomeShelfLayout.list.rawValue
    @AppStorage("Reader.shelfSort") private var shelfSortRaw = HomeShelfSort.manual.rawValue
    // 两类原生 Menu 均由 iOS 管理弹出和关闭，不保存额外的显示状态或按钮坐标。
    @AppStorage("Reader.theme") private var sharedTheme = "system"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    private var shelfLayout: HomeShelfLayout { HomeShelfLayout(rawValue: shelfLayoutRaw) ?? .list }
    // 兼容升级前存储的 author，避免旧偏好失效。
    private var shelfSort: HomeShelfSort {
        if shelfSortRaw == "author" { return .newlyAdded }
        return HomeShelfSort(rawValue: shelfSortRaw) ?? .manual
    }
    private var deletionDialogTitle: String {
        switch pendingDeletion {
        case .single: return "确认移除本书"
        case .multiple(let ids): return "确认删除\(ids.count)本书？"
        case nil: return "确认删除"
        }
    }
    private var shelfAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86)
    }

    private var sortedBooks: [BookItem] {
        shelfSort.sorted(store.books, manualOrder: store.manualOrder, lastOpened: store.lastOpenedTime)
    }

    private var appColorScheme: ColorScheme? {
        switch sharedTheme {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                Image(systemName: "house.fill")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.top, 16)
                    .padding(.bottom, 18)
                    .accessibilityLabel("主页")
                    .background {
                        GeometryReader { header in
                            Color.clear.preference(
                                key: ShelfTitleBottomKey.self,
                                value: header.frame(in: .named("readerShelfScroll")).maxY
                            )
                        }
                    }
                // 相同的源数据可以在两种排版中共享选择与拖放状态。
                Group {
                    if shelfLayout == .list {
                        LazyVStack(spacing: 0) {
                            Divider().padding(.horizontal, 24)
                            ForEach(sortedBooks) { book in
                                shelfReorderable(book) {
                                    row(for: book)
                                }
                                Divider().padding(.horizontal, 24)
                            }
                        }
                        .transition(.opacity)
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                             GridItem(.flexible(), spacing: 14)], spacing: 18) {
                            ForEach(sortedBooks) { book in
                                shelfReorderable(book) {
                                    gridCard(for: book)
                                }
                            }
                        }
                        .padding(.horizontal, 19)
                        .padding(.top, 12)
                        .transition(.opacity)
                    }
                }
                .animation(shelfAnimation, value: shelfLayoutRaw)
                .animation(shelfAnimation, value: shelfSortRaw)
                Text("\(store.books.count)本书")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 22)
                    .padding(.bottom, 28)
            }
            .coordinateSpace(name: "readerShelfScroll")
            .scrollDisabled(draggingBookID != nil)
            .onPreferenceChange(ShelfTitleBottomKey.self) { bottom in
                let compact = bottom < 22
                if shelfTitleCollapsed != compact { shelfTitleCollapsed = compact }
            }
            .onPreferenceChange(ShelfBookFramesKey.self) { frames in
                if shelfBookFrames != frames { shelfBookFrames = frames }
            }
            .onChange(of: shelfDragGestureActive) { _, active in
                if !active { finishShelfDrag() }
            }
            // 批量选择时恢复底部圆角矩形删除按钮，未选择灰色、选中红色。
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // Only the existing bulk-delete action occupies the bottom safe area.
                // Playback lives on the active book's cover instead of a second bar.
                if selectingBooks {
                    Button {
                        guard !checkedBooks.isEmpty else { return }
                        pendingDeletion = .multiple(checkedBooks)
                    } label: {
                        Label(checkedBooks.isEmpty ? "删除" : "删除（\(checkedBooks.count)）",
                              systemImage: "trash")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(checkedBooks.isEmpty ? Color.secondary : .white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(checkedBooks.isEmpty
                                        ? Color(uiColor: .secondarySystemFill) : .red,
                                        in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .disabled(checkedBooks.isEmpty)
                    .accessibilityLabel("删除已选中的\(checkedBooks.count)本书")
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                    .padding(.bottom, 12)
                    .background(Color(uiColor: .systemBackground))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .animation(shelfAnimation, value: checkedBooks.isEmpty)
                }
            }
            .animation(shelfAnimation, value: selectingBooks)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if shelfTitleCollapsed {
                        Image(systemName: "house.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.primary)
                            .accessibilityLabel("主页")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if selectingBooks {
                        Button("完成") { finishSelecting() }
                            .font(.system(size: 17, weight: .semibold))
                    } else {
                        Menu {
                            shelfMenuItems
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(Color(uiColor: .label))
                                .frame(width: 30, height: 30)
                                .background(Color(uiColor: ReaderMenuPalette.card), in: Circle())
                                .shadow(color: .black.opacity(0.20), radius: 5, y: 3)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .menuOrder(.fixed)
                        .accessibilityLabel("藏书功能菜单")
                    }
                }
            }
            .fileImporter(isPresented: $importing,
                          allowedContentTypes: [.plainText, .epub, .pdf]) { result in
                guard !importBusy else { return }
                do {
                    let url = try result.get()
                    importBusy = true
                    Task { @MainActor in
                        defer { importBusy = false }
                        do {
                            let outcome = try await store.importBookAsync(from: url)
                            if case .alreadyAdded = outcome {
                                alertTitle = "已添加"
                                errorMessage = "此书已在藏书中，无需重复导入。"
                                showingError = true
                            }
                        } catch { report(error) }
                    }
                } catch { report(error) }
            }
            .confirmationDialog(
                deletionDialogTitle,
                isPresented: Binding(
                    get: { pendingDeletion != nil },
                    set: { if !$0 { pendingDeletion = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let deletion = pendingDeletion {
                    switch deletion {
                    case .single(let book):
                        Button("移除", role: .destructive) {
                            do { try store.remove(book) } catch { report(error) }
                            pendingDeletion = nil
                        }
                    case .multiple(let ids):
                        Button("删除\(ids.count)本书", role: .destructive) {
                            do {
                                try store.removeSelectedBooks(ids)
                                finishSelecting()
                            } catch {
                                checkedBooks = ids.intersection(Set(store.books.map(\.id)))
                                report(error)
                            }
                            pendingDeletion = nil
                        }
                    }
                }
                Button("取消", role: .cancel) { pendingDeletion = nil }
            } message: {
                Text("书籍及其文件将移入「最近删除」，可在藏书功能菜单中恢复。")
            }
            .sheet(isPresented: $showingTrash) {
                NavigationStack {
                    List {
                        if store.trashEntries.isEmpty {
                            ContentUnavailableView("没有已删除的书籍", systemImage: "trash")
                        }
                        ForEach(store.trashEntries) { entry in
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.book.title).font(.headline)
                                    Text(entry.removedAt, style: .date).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("恢复") {
                                    do { try store.restoreFromTrash(entry) }
                                    catch { report(error) }
                                }
                                .buttonStyle(.borderedProminent)
                                Button("永久删除", role: .destructive) {
                                    trashPendingPurge = entry
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    .navigationTitle("最近删除")
                    .confirmationDialog("永久删除这本书？", isPresented: Binding(
                        get: { trashPendingPurge != nil },
                        set: { if !$0 { trashPendingPurge = nil } }
                    )) {
                        Button("永久删除（不可恢复）", role: .destructive) {
                            if let item = trashPendingPurge {
                                do { try store.emptyTrashEntry(item) }
                                catch { report(error) }
                            }
                            trashPendingPurge = nil
                        }
                    } message: { Text("将彻底删除回收站内的书籍文件，此操作无法撤销。") }
                    .toolbar { ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") { showingTrash = false }
                    }}
                }
            }
            .alert("书库恢复", isPresented: Binding(
                get: { store.recoveryMessage != nil },
                set: { if !$0 { store.dismissRecoveryMessage() } }
            )) { Button("确定") { store.dismissRecoveryMessage() } }
              message: { Text(store.recoveryMessage ?? "") }
            .sheet(isPresented: $renaming) {
                NavigationStack {
                    Form {
                        TextField("书名", text: $renameValue)
                        TextField("作者（可留空）", text: $authorValue)
                        TextField("国家（例如：美国，可留空）", text: $countryValue)
                    }
                    .navigationTitle("编辑图书信息")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("取消") { renaming = false }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("保存") {
                                guard let selectedBook else { return }
                                do {
                                    try store.editBook(selectedBook, title: renameValue,
                                                       author: authorValue, country: countryValue)
                                    renaming = false
                                } catch { report(error) }
                            }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .alert(alertTitle, isPresented: $showingError) {
                Button("确定", role: .cancel) {}
            } message: { Text(errorMessage) }
        }
        .overlay {
            if let id = draggingBookID, let book = store.books.first(where: { $0.id == id }) {
                GeometryReader { root in
                    Group {
                        if shelfLayout == .grid { gridCard(for: book) }
                        else { row(for: book) }
                    }
                    .frame(width: dragFrame.width, height: dragFrame.height)
                    .background(Color(uiColor: .systemBackground).opacity(0.92))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .shadow(radius: 10, y: 4)
                    .position(x: dragPoint.x - root.frame(in: .global).minX,
                              y: dragPoint.y - root.frame(in: .global).minY)
                }
                .allowsHitTesting(false)
            }
        }
        .onDisappear {
            finishShelfDrag()
            queuedMenuAction = nil
        }
        .onChange(of: scenePhase) { _, phase in
            // 不强行改变系统菜单状态；离开前台只清理拖拽和未提交的操作。
            if phase != .active {
                finishShelfDrag()
                queuedMenuAction = nil
            }
        }
        .onChange(of: shelfSortRaw) { _, _ in finishShelfDrag() }
        .onChange(of: shelfLayoutRaw) { _, _ in finishShelfDrag() }
        .onChange(of: store.books.map(\.id)) { _, ids in
            // LazyVStack/网格更新后，清理已经不存在的选择或拖拽目标。
            let valid = Set(ids)
            checkedBooks.formIntersection(valid)
            shelfBookFrames = shelfBookFrames.filter { valid.contains($0.key) }
            if let draggingBookID, !valid.contains(draggingBookID) { finishShelfDrag() }
        }
        .preferredColorScheme(appColorScheme)
    }

    private func finishShelfDrag() {
        draggingBookID = nil
        lastDragTarget = nil
    }

    @ViewBuilder
    private func shelfReorderable<Content: View>(_ book: BookItem,
                                                 @ViewBuilder content: () -> Content) -> some View {
        if shelfSort == .manual && !selectingBooks {
            content()
                .contentShape(Rectangle())
                .opacity(draggingBookID == book.id ? 0 : 1)
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(key: ShelfBookFramesKey.self,
                                               value: [book.id: geo.frame(in: .global)])
                    }
                }
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.3)
                        .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
                        .updating($shelfDragGestureActive) { _, state, _ in state = true }
                        .onChanged { phase in
                            guard case .second(true, let drag) = phase else { return }
                            if draggingBookID == nil {
                                guard let frame = shelfBookFrames[book.id] else { return }
                                dragFrame = frame
                                dragPoint = CGPoint(x: frame.midX, y: frame.midY)
                                draggingBookID = book.id
                            }
                            guard let drag else { return }
                            dragPoint = CGPoint(x: dragFrame.midX + drag.translation.width,
                                                y: dragFrame.midY + drag.translation.height)
                            guard let target = shelfBookFrames.first(where: {
                                $0.key != book.id && $0.value.contains(drag.location)
                            })?.key, target != lastDragTarget else { return }
                            lastDragTarget = target
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                store.moveManualBook(book.id, onto: target)
                            }
                        }
                        .onEnded { _ in finishShelfDrag() }
                )
        } else {
            content()
        }
    }

    private func openBook(_ book: BookItem) -> ReaderView {
        ReaderView(book: book,
                   fileURL: store.bookURL(book),
                   cacheURL: store.cacheURL(book),
                   store: store)
    }

    @ViewBuilder
    private func bookTapTarget<Content: View>(_ book: BookItem,
                                              @ViewBuilder label: () -> Content) -> some View {
        if selectingBooks {
            Button { toggleChecked(book) } label: { label() }
                .buttonStyle(.plain)
        } else {
            NavigationLink {
                openBook(book).onAppear { store.noteBookOpened(book) }
            } label: { label() }
                .buttonStyle(.plain)
                .disabled(draggingBookID != nil)
        }
    }

    private func selectionCircle(_ book: BookItem) -> some View {
        let isChecked = checkedBooks.contains(book.id)
        let selectedFill: Color = colorScheme == .dark ? .white : .black
        let selectedTick: Color = colorScheme == .dark ? .black : .white

        return ZStack {
            Circle()
                .strokeBorder(Color.primary.opacity(0.62), lineWidth: 1.8)
                .opacity(isChecked ? 0 : 1)
            Circle()
                .fill(selectedFill)
                .opacity(isChecked ? 1 : 0)
            Image(systemName: "checkmark")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(selectedTick)
                .scaleEffect(isChecked ? 1 : 0.60)
                .opacity(isChecked ? 1 : 0)
        }
        .frame(width: 25, height: 25)
        .scaleEffect(isChecked ? 1.055 : 1)
        .frame(width: 40, height: 48)
        .contentShape(Rectangle())
        .shadow(color: .black.opacity(isChecked ? 0.14 : 0), radius: 2, y: 1)
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.73),
                   value: isChecked)
        .accessibilityLabel(isChecked ? "取消选择\(book.title)" : "选择\(book.title)")
    }

    private func toggleChecked(_ book: BookItem) {
        UISelectionFeedbackGenerator().selectionChanged()
        withAnimation(shelfAnimation) {
            if checkedBooks.contains(book.id) { checkedBooks.remove(book.id) }
            else { checkedBooks.insert(book.id) }
        }
    }

    private func finishSelecting() {
        withAnimation(shelfAnimation) {
            selectingBooks = false
            checkedBooks.removeAll()
        }
    }

    private func row(for book: BookItem) -> some View {
        HStack(spacing: 0) {
            if selectingBooks {
                Button { toggleChecked(book) } label: { selectionCircle(book) }
                    .buttonStyle(.plain)
                    .transition(.asymmetric(
                        insertion: .offset(x: -14).combined(with: .opacity)
                            .combined(with: .scale(scale: 0.82)),
                        removal: .opacity.combined(with: .scale(scale: 0.88))))
            }
            HStack(spacing: 16) {
                // Keep the cover control separate from NavigationLink: placing a Button
                // inside the NavigationLink label can trigger unintended navigation.
                shelfCoverTarget(book, width: 64, height: 92)
                    .scaleEffect(checkedBooks.contains(book.id) ? 1.045 : 1)
                    .animation(shelfAnimation, value: checkedBooks.contains(book.id))
                    .frame(width: 64, height: 92)

                bookTapTarget(book) {
                    HStack {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(book.title)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            Text(book.authorDisplay)
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                            bookStatus(for: book)
                        }
                        Spacer(minLength: 4)
                    }
                    .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
                    .contentShape(Rectangle())
                }
            }
            if !selectingBooks {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    bookActionMenu(for: book, symbolSize: 22)
                        .accessibilityLabel("图书操作：\(book.title)")
                }
                .frame(width: 32, height: 92)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, selectingBooks ? 18 : 24)
        .padding(.vertical, 20)
        .animation(shelfAnimation, value: selectingBooks)
    }

    /// Active-cover play/pause is a sibling of the book navigation target.
    /// For all other books (and while multi-selecting), tapping the cover retains
    /// the previous navigation or selection behavior.
    private func shelfCoverTarget(_ book: BookItem, width: CGFloat, height: CGFloat) -> some View {
        bookTapTarget(book) {
            bookCover(for: book, width: width, height: height)
        }
        .overlay {
            if !selectingBooks, store.playbackBookID == book.id {
                ShelfCoverPlaybackControl(speech: store.playbackSpeech, bookTitle: book.title) {
                    toggleShelfPlayback(for: book)
                }
            }
        }
    }

    /// The shelf owns the same SpeechManager instance as ReaderView. Toggling it
    /// directly avoids a stale ReaderView command registration after navigation.
    /// An active session already holds its selected voice and speed, so the
    /// fallback parameters are never applied when resuming or pausing here.
    private func toggleShelfPlayback(for book: BookItem) {
        guard store.playbackBookID == book.id, store.playbackSpeech.isActive else { return }
        let speech = store.playbackSpeech
        speech.toggle(chunks: [], rate: 1.0, voiceID: MicrosoftVoices.defaultID)
        ReaderNowPlayingManager.shared.publishPlaybackState(
            bookID: book.id.uuidString,
            isPlaying: speech.isActive && !speech.isPaused
        )
    }

    private func bookCover(for book: BookItem, width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            if let cover = store.coverImage(for: book) {
                Image(uiImage: cover)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
            } else {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color(red: 0.20, green: 0.37, blue: 0.61))
                Text(book.title)
                    .font(.system(size: width < 90 ? 12 : 16, weight: .medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .padding(8)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .shadow(color: .black.opacity(0.15), radius: 4, y: 3)
    }

    // 两列继续保留；封面线性尺寸缩至约 87%，视觉面积约为旧版的 75%。
    // 不显示标题/作者/国家，文字信息仅在辅助功能名称里保留。
    private func gridCard(for book: BookItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { coverGeo in
                shelfCoverTarget(book, width: coverGeo.size.width,
                                 height: coverGeo.size.height)
                        // 网格进入选择态时轻度虚化；勾选后封面略微放大。
                        .blur(radius: selectingBooks && !checkedBooks.contains(book.id) ? 2 : 0)
                        .scaleEffect(checkedBooks.contains(book.id) ? 1.04 : 1)
                        .animation(shelfAnimation, value: selectingBooks)
                        .animation(shelfAnimation, value: checkedBooks.contains(book.id))
                        .frame(maxWidth: .infinity)
                .overlay(alignment: .topLeading) {
                    if selectingBooks {
                        Button { toggleChecked(book) } label: { selectionCircle(book) }
                            .buttonStyle(.plain)
                            .padding(2)
                    }
                }
            }
            .aspectRatio(0.73, contentMode: .fit)
            HStack(alignment: .center, spacing: 5) {
                bookStatus(for: book)
                Spacer(minLength: 0)
                if !selectingBooks {
                    bookActionMenu(for: book, symbolSize: 15)
                        .accessibilityLabel("图书操作：\(book.title)")
                }
            }
            .frame(height: 32)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(book.title)
    }

    // MARK: - 系统原生菜单
    // Menu 的呈现/取消、按钮命中及互斥由 UIKit / SwiftUI 管理；不再使用全屏透明遮罩。
    @ViewBuilder
    private var shelfMenuItems: some View {
        Button {
            withAnimation(shelfAnimation) {
                selectingBooks = true
                checkedBooks.removeAll()
            }
        } label: {
            Label("选择", systemImage: "checkmark.circle")
        }

        Divider()

        Button {
            withAnimation(shelfAnimation) { shelfLayoutRaw = HomeShelfLayout.grid.rawValue }
        } label: {
            Label("网格", systemImage: shelfLayout == .grid ? "checkmark" : "square.grid.2x2")
        }
        Button {
            withAnimation(shelfAnimation) { shelfLayoutRaw = HomeShelfLayout.list.rawValue }
        } label: {
            Label("列表", systemImage: shelfLayout == .list ? "checkmark" : "list.bullet")
        }

        Divider()

        Menu {
            ForEach(HomeShelfSort.allCases, id: \.self) { mode in
                Button {
                    withAnimation(shelfAnimation) { shelfSortRaw = mode.rawValue }
                } label: {
                    if shelfSort == mode {
                        Label(mode.displayName, systemImage: "checkmark")
                    } else {
                        Text(mode.displayName)
                    }
                }
            }
        } label: {
            Label("排序方式…", systemImage: "arrow.up.arrow.down")
        }

        Divider()

        Button {
            queueMenuAction(.importBook)
        } label: {
            Label("导入", systemImage: "plus")
        }

        Divider()
        Button {
            store.refreshTrash()
            showingTrash = true
        } label: {
            Label("最近删除（\(store.trashEntries.count)）", systemImage: "trash")
        }
    }

    private func bookActionMenu(for book: BookItem, symbolSize: CGFloat) -> some View {
        Menu {
            Button {
                queueMenuAction(.toggleFinished(book.id))
            } label: {
                Label(store.isReadFinished(book) ? "取消已读完" : "标记已读完",
                      systemImage: store.isReadFinished(book)
                        ? "arrow.uturn.backward.circle" : "checkmark.circle")
            }

            Button {
                queueMenuAction(.rename(book.id))
            } label: {
                Label("重新命名", systemImage: "pencil")
            }

            Button(role: .destructive) {
                queueMenuAction(.remove(book.id))
            } label: {
                Label("移除…", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: symbolSize, weight: .bold))
                .foregroundStyle(Color(uiColor: .label))
                .frame(width: 32, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .menuOrder(.fixed)
        .disabled(draggingBookID != nil)
    }

    // 所有原生 Menu 的导入、改名、删除先经过同一个互斥操作槽。
    // 下一次主线程循环再触发 SwiftUI sheet / confirmationDialog / fileImporter，
    // 避免系统菜单与模态界面在同一轮视图更新中争抢呈现。
    private func queueMenuAction(_ action: ShelfQueuedMenuAction) {
        queuedMenuAction = action
        DispatchQueue.main.async {
            guard queuedMenuAction == action else { return }
            queuedMenuAction = nil

            switch action {
            case .importBook:
                importing = true
            case .toggleFinished(let bookID):
                guard let book = store.books.first(where: { $0.id == bookID }) else { return }
                do {
                    if store.isReadFinished(book) {
                        try store.cancelFinished(book)
                    } else {
                        try store.markFinished(book)
                    }
                } catch { report(error) }
            case .rename(let bookID):
                guard let book = store.books.first(where: { $0.id == bookID }) else { return }
                selectedBook = book
                renameValue = book.title
                authorValue = book.author ?? ""
                countryValue = book.country ?? ""
                renaming = true
            case .remove(let bookID):
                guard let book = store.books.first(where: { $0.id == bookID }) else { return }
                selectedBook = book
                pendingDeletion = .single(book)
            }
        }
    }

    // MARK: - 书籍状态：固定宽高 + 局部淡入淡出，列表与封面保持原位。
    private func bookStatus(for book: BookItem) -> some View {
        let status = store.readingStatus(book)
        let finished = store.isReadFinished(book)
        let showingProgress = !finished && status.started
        let showingNew = !finished && !status.started
        let motion: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.26)

        return ZStack(alignment: .leading) {
            Text("已读完")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.green, in: Capsule())
                .opacity(finished ? 1 : 0)
                .scaleEffect(finished ? 1 : 0.94, anchor: .leading)
                .offset(y: finished ? 0 : 2)

            Text("\(status.percent)%")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .opacity(showingProgress ? 1 : 0)
                .offset(y: showingProgress ? 0 : 2)

            Text("新增")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.blue, in: Capsule())
                .opacity(showingNew ? 1 : 0)
                .scaleEffect(showingNew ? 1 : 0.94, anchor: .leading)
                .offset(y: showingNew ? 0 : 2)
        }
        // 三种状态始终占据完全相同的空间，不触发布局重算及滚动锚点漂移。
        .frame(width: 72, height: 26, alignment: .leading)
        .animation(motion, value: finished)
        .animation(motion, value: status.started)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(finished ? "已读完" : (status.started ? "已阅读\(status.percent)%" : "新增"))
    }

    private func report(_ error: Error) {
        alertTitle = "操作失败"
        errorMessage = error.localizedDescription
        showingError = true
    }
}

