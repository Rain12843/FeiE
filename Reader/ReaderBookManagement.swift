import SwiftUI
import Combine
import AVFoundation
import MicrosoftCognitiveServicesSpeech
import UniformTypeIdentifiers
import PDFKit
import CoreText
import CryptoKit
import Security

// MARK: - 书籍导入结果
enum BookImportResult {
    case added
    case alreadyAdded
}

// MARK: - 书籍模型
struct BookItem: Identifiable, LibraryBookRecord {
    let id: UUID
    var title: String
    let fileName: String
    let createdAt: Date
    // 新字段均可选，兼容旧版 books.json
    var author: String? = nil
    var country: String? = nil
    var coverFileName: String? = nil
    var metadataScanned: Bool? = nil
    var metadataVersion: Int? = nil
    // 使用可选字段，兼容之前已经保存的 books.json
    var isFinished: Bool? = nil
    // 可选字段兼容历史书库，并避免重复导入时反复计算旧书 SHA-256。
    var fileSize: Int64? = nil
    var sha256: String? = nil

    var authorDisplay: String {
        let name = (author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "作者未知" }
        let nation = (country ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return nation.isEmpty ? name : "【\(nation)】\(name)"
    }

    var fileType: String {
        (fileName as NSString).pathExtension.lowercased()
    }
}

enum ReaderError: LocalizedError {
    case unsupportedFormat
    case emptyFile
    case emptyTitle
    case invalidPDF
    case noText
    case fileTooLarge

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat: return "仅支持 TXT、EPUB、PDF"
        case .emptyFile: return "文件为空或没有内容"
        case .emptyTitle: return "书名不能为空"
        case .invalidPDF: return "PDF 文件无法打开"
        case .noText: return "未找到可阅读的文字，请检查文件编码或格式"
        case .fileTooLarge: return "单本书籍最大 100 MB，超过限制无法导入"
        }
    }
}

// 按 100 MiB (104,857,600 字节) 限制单个原始书籍文件。旧书不受影响。
enum ReaderLocalImportLimit {
    static let maximumBytes: Int64 = 100 * 1024 * 1024

    static func validate(_ size: Int64) throws {
        guard size > 0 else { throw ReaderError.emptyFile }
        guard size <= maximumBytes else { throw ReaderError.fileTooLarge }
    }
}

// MARK: - 本地书库（保存书籍和名称）
final class BookStore: ObservableObject {
    @Published private(set) var books: [BookItem] = []
    @Published private(set) var manualOrder: [UUID] = []
    // Playback survives navigation back to the shelf.
    let playbackSpeech = SpeechManager()
    @Published var playbackBookID: UUID?

    private static let metadataQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Reader.Metadata"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    private let fm = FileManager.default
    // 封面图片只从磁盘读取一次，避免从阅读页返回时反复解码。
    private let coverCache = NSCache<NSString, UIImage>()
    private let directory: URL
    private let defaults: UserDefaults
    @Published private(set) var recoveryMessage: String?
    @Published private(set) var trashEntries: [LibraryRecoveryManager.TrashEntry<BookItem>] = []
    private var libraryReady = false

    private var indexURL: URL {
        directory.appendingPathComponent("books.json")
    }

    init(directory libraryDirectory: URL? = nil, defaults: UserDefaults = .standard) {
        self.directory = libraryDirectory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Books", isDirectory: true)
        self.defaults = defaults
        // Drive native Now Playing from the shared audio engine, not from a
        // SwiftUI view that may disappear while narration continues.
        playbackSpeech.onTransportStateChange = { [weak self] in
            let publish = { @MainActor [weak self] in
                guard let self, let id = self.playbackBookID else { return }
                ReaderNowPlayingManager.shared.publishPlaybackState(
                    bookID: id.uuidString,
                    isPlaying: self.playbackSpeech.isActive && !self.playbackSpeech.isPaused
                )
            }
            // App and remote actions already run on main. Publish before returning,
            // including stop/error after the reader view has disappeared.
            if Thread.isMainThread {
                MainActor.assumeIsolated(publish)
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated(publish) }
            }
        }
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let result: LibraryRecoveryManager.LoadResult<BookItem> = try LibraryRecoveryManager.loadOrRecover(
                directory: directory,
                recoverItem: { file, id in
                    BookItem(id: id, title: "找回的书籍 · " + String(id.uuidString.prefix(8)),
                             fileName: file.lastPathComponent, createdAt: Date())
                }
            )
            books = result.books
            recoveryMessage = result.message
            libraryReady = true
            refreshTrash()
            // 顺序独立于 books.json，兼容已有书库和旧版本数据。
            let saved = defaults.stringArray(forKey: "Reader.shelfManualOrder") ?? []
            let valid = Set(books.map(\.id))
            var order: [UUID] = []
            for id in saved.compactMap(UUID.init(uuidString:)) where valid.contains(id) {
                if !order.contains(id) { order.append(id) }
            }
            for book in books where !order.contains(book.id) { order.append(book.id) }
            manualOrder = order
            defaults.removeObject(forKey: "Reader.shelfFreshImports")
            // Revisit legacy extraction failures once after this parser upgrade.
            for book in books where book.metadataScanned != true ||
                (book.fileType == "epub" && (book.metadataVersion ?? 0) < 2) {
                scanMetadata(for: book)
            }
        } catch {
            recoveryMessage = "书库初始化失败，已禁止写入以保护原数据：\(error.localizedDescription)"
            print("【Reader】书库加载失败：\(error)")
        }
    }

    private func save(_ items: [BookItem]) throws {
        guard libraryReady else { throw CocoaError(.fileWriteNoPermission) }
        try LibraryRecoveryManager.commitIndex(items, replacing: books, in: directory)
    }

    func dismissRecoveryMessage() { recoveryMessage = nil }

    func refreshTrash() {
        trashEntries = LibraryRecoveryManager.trashEntries(in: directory, as: BookItem.self)
    }

    func restoreFromTrash(_ entry: LibraryRecoveryManager.TrashEntry<BookItem>) throws {
        guard libraryReady else { throw CocoaError(.fileWriteNoPermission) }
        let updated = books.contains(where: { $0.id == entry.book.id }) ? books : books + [entry.book]
        try LibraryRecoveryManager.restore(entry, replacing: books, with: updated, in: directory)
        books = updated
        if !manualOrder.contains(entry.book.id) { manualOrder.append(entry.book.id) }
        defaults.set(manualOrder.map(\.uuidString), forKey: "Reader.shelfManualOrder")
        refreshTrash()
    }

    func emptyTrashEntry(_ entry: LibraryRecoveryManager.TrashEntry<BookItem>) throws {
        try LibraryRecoveryManager.permanentlyDelete(entry, in: directory)
        refreshTrash()
    }

    // 书架排序、打开时间与阅读进度分开存储，不修改原书籍模型。
    func lastOpenedTime(for book: BookItem) -> TimeInterval {
        defaults.double(forKey: "Reader.lastOpened.\(book.id.uuidString)")
    }

    func noteBookOpened(_ book: BookItem) {
        defaults.set(Date().timeIntervalSince1970,
                                  forKey: "Reader.lastOpened.\(book.id.uuidString)")
        progressRefresh &+= 1
    }

    // 拖到目标卡片上：往下拖时排在目标之后，往上拖时排在目标之前。
    // 先记住目标的原索引，避免移除源书后索引变化造成放置失败。
    func moveManualBook(_ source: UUID, onto destination: UUID) {
        guard source != destination,
              let from = manualOrder.firstIndex(of: source),
              let to = manualOrder.firstIndex(of: destination) else { return }
        var updated = manualOrder
        updated.remove(at: from)
        updated.insert(source, at: min(to, updated.count))
        guard updated != manualOrder else { return }
        manualOrder = updated
        defaults.set(updated.map(\.uuidString), forKey: "Reader.shelfManualOrder")
    }

    func removeSelectedBooks(_ ids: Set<UUID>) throws {
        // 复用单本移除的文件与进度清理逻辑。
        for book in books where ids.contains(book.id) { try remove(book) }
    }

    // 每本书的阅读状态保存在 UserDefaults，与 books.json 的现有结构兼容。
    @Published private(set) var progressRefresh = 0

    private func startedKey(_ book: BookItem) -> String {
        "Reader.started.\(book.id.uuidString)"
    }

    private func percentKey(_ book: BookItem) -> String {
        "Reader.percent.\(book.id.uuidString)"
    }

    func readingStatus(_ book: BookItem) -> (started: Bool, percent: Int) {
        // 已读完状态优先于进度缓存；再次打开阅读也不会消失。
        if book.isFinished == true { return (true, 100) }
        let defaults = self.defaults
        let started = defaults.bool(forKey: startedKey(book)) ||
            defaults.object(forKey: "Reader.progress.\(book.id.uuidString)") != nil
        let percent = min(100, max(0, defaults.integer(forKey: percentKey(book))))
        return (started, percent)
    }

    func recordProgress(_ book: BookItem, location: Int, total: Int, atEnd: Bool) {
        let defaults = self.defaults
        let percentage = atEnd ? 100 : min(99, max(0,
            Int(Double(max(0, location)) / Double(max(1, total)) * 100)))
        defaults.set(true, forKey: startedKey(book))
        defaults.set(percentage, forKey: percentKey(book))
        progressRefresh &+= 1
    }

    func markStarted(_ book: BookItem) {
        let old = readingStatus(book)
        guard !old.started else { return }
        defaults.set(true, forKey: startedKey(book))
        progressRefresh &+= 1
    }

    // 手动标记已读完，或自然阅读进度达到 100%，统一显示“读完”。
    func isReadFinished(_ book: BookItem) -> Bool {
        book.isFinished == true || readingStatus(book).percent >= 100
    }

    // 手动标记前保存原来的阅读状态，取消时可以恢复。
    func markFinished(_ book: BookItem) throws {
        guard let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        let currentBook = books[index]
        guard !isReadFinished(currentBook) else { return }

        let statusBefore = readingStatus(currentBook)
        var updated = books
        updated[index].isFinished = true
        try save(updated)
        books = updated

        let defaults = self.defaults
        let id = book.id.uuidString
        defaults.set(statusBefore.percent, forKey: "Reader.previousPercent.\(id)")
        defaults.set(statusBefore.started, forKey: "Reader.previousStarted.\(id)")
        defaults.set(true, forKey: startedKey(book))
        defaults.set(100, forKey: percentKey(book))
        progressRefresh &+= 1
    }

    // 已读完菜单反向操作：手动标记恢复原进度；自然 100% 则暂回到 99%。
    func cancelFinished(_ book: BookItem) throws {
        guard let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        let currentBook = books[index]
        guard isReadFinished(currentBook) else { return }

        let wasManuallyFinished = currentBook.isFinished == true
        if wasManuallyFinished {
            var updated = books
            updated[index].isFinished = false
            try save(updated)
            books = updated
        }

        let defaults = self.defaults
        let id = book.id.uuidString
        let previousPercentKey = "Reader.previousPercent.\(id)"
        let previousStartedKey = "Reader.previousStarted.\(id)"
        let restoredPercent = wasManuallyFinished
            ? (defaults.object(forKey: previousPercentKey) as? Int ?? 99)
            : 99
        let restoredStarted = wasManuallyFinished
            ? (defaults.object(forKey: previousStartedKey) as? Bool ?? true)
            : true

        defaults.set(min(99, max(0, restoredPercent)), forKey: percentKey(book))
        if restoredStarted {
            defaults.set(true, forKey: startedKey(book))
        } else {
            defaults.removeObject(forKey: startedKey(book))
        }
        defaults.removeObject(forKey: previousPercentKey)
        defaults.removeObject(forKey: previousStartedKey)
        progressRefresh &+= 1
    }

    func bookURL(_ book: BookItem) -> URL {
        directory.appendingPathComponent(book.fileName)
    }

    func cacheURL(_ book: BookItem) -> URL {
        directory.appendingPathComponent("\(book.id.uuidString).cache.txt")
    }

    func coverImage(for book: BookItem) -> UIImage? {
        guard let file = book.coverFileName else { return nil }
        let key = file as NSString
        if let cached = coverCache.object(forKey: key) { return cached }
        guard let image = UIImage(contentsOfFile: directory.appendingPathComponent(file).path) else { return nil }
        coverCache.setObject(image, forKey: key)
        return image
    }

    // 在后台提取封面及作者，避免导入时卡住首页；不覆盖用户手动编辑的字段
    private func scanMetadata(for book: BookItem) {
        let source = bookURL(book)
        Self.metadataQueue.addOperation { [weak self] in
            let info = BookMetadataExtractor.read(url: source, type: book.fileType)
            DispatchQueue.main.async { [weak self] in
                guard let self, let i = self.books.firstIndex(where: { $0.id == book.id }) else { return }
                var updated = self.books
                updated[i].metadataScanned = true
                updated[i].metadataVersion = 2
                if (updated[i].author ?? "").isEmpty { updated[i].author = info.author }
                if (updated[i].country ?? "").isEmpty { updated[i].country = info.country }
                if let jpeg = info.coverJPEG, updated[i].coverFileName == nil ||
                    !self.fm.fileExists(atPath: self.directory.appendingPathComponent(updated[i].coverFileName ?? "").path) {
                    let file = "\(book.id.uuidString).cover.jpg"
                    let dest = self.directory.appendingPathComponent(file)
                    if (try? jpeg.write(to: dest, options: .atomic)) != nil {
                        self.coverCache.removeObject(forKey: file as NSString)
                        updated[i].coverFileName = file
                    }
                }
                do {
                    try self.save(updated)
                    self.books = updated
                } catch {
                    print("【Reader】书籍元数据保存失败：\(error)")
                }
            }
        }
    }

    // “重命名”窗口同时允许手动补全作者和国家
    func editBook(_ book: BookItem, title: String, author: String, country: String) throws {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ReaderError.emptyTitle }
        guard let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        var updated = books
        updated[index].title = name
        updated[index].author = author.trimmingCharacters(in: .whitespacesAndNewlines)
        updated[index].country = country.trimmingCharacters(in: .whitespacesAndNewlines)
        try save(updated)
        books = updated
    }

    /// 文件选择器的 iCloud/本地大 TXT 都可能持续复制数秒；绝不在主线程做 SHA256 和拷贝。
    /// 只在后台准备临时文件；books.json 变更仍在调用者（主线程）上提交。
    @MainActor
    func importBookAsync(from source: URL) async throws -> BookImportResult {
        guard libraryReady else { throw CocoaError(.fileWriteNoPermission) }
        let ext = source.pathExtension.lowercased()
        guard ["txt", "epub", "pdf"].contains(ext) else { throw ReaderError.unsupportedFormat }
        let existing = books.filter { $0.fileType == ext }
        let root = directory
        let prepared = try await Task.detached(priority: .userInitiated) { () throws -> (URL, String, Int64, String) in
            let grant = source.startAccessingSecurityScopedResource()
            defer { if grant { source.stopAccessingSecurityScopedResource() } }
            if let size = (try? source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                try ReaderLocalImportLimit.validate(Int64(size))
            }
            let temp = root.appendingPathComponent("\(UUID().uuidString).importing")
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            FileManager.default.createFile(atPath: temp.path, contents: nil)
            let output = try FileHandle(forWritingTo: temp)
            defer { try? output.close() }
            do {
                var hasher = SHA256()
                var count: Int64 = 0
                while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                    try Task.checkCancellation()
                    let nextCount = count + Int64(chunk.count)
                    try ReaderLocalImportLimit.validate(nextCount)
                    hasher.update(data: chunk)
                    try output.write(contentsOf: chunk)
                    count = nextCount
                }
                try ReaderLocalImportLimit.validate(count)
                let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                return (temp, hash, count, source.deletingPathExtension().lastPathComponent)
            } catch {
                try? FileManager.default.removeItem(at: temp)
                throw error
            }
        }.value
        let (temp, fingerprint, size, title) = prepared
        defer { try? fm.removeItem(at: temp) }
        try Task.checkCancellation()
        // 仅对同类型、同大小的候选书校验 SHA-256；已保存的指纹无需再次读取。
        // 旧书首次比较所得的 SHA-256 会写回 books.json，后续导入复用它。
        let candidates = existing.filter { item in
            let file = root.appendingPathComponent(item.fileName)
            let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            return bytes.map(Int64.init) == size
        }
        let comparison = try await Task.detached(priority: .userInitiated) { () throws -> (Bool, [UUID: String]) in
            var recovered: [UUID: String] = [:]
            for item in candidates {
                try Task.checkCancellation()
                let hash: String
                if let saved = item.sha256, !saved.isEmpty, item.fileSize == size {
                    hash = saved
                } else {
                    let reader = try FileHandle(forReadingFrom: root.appendingPathComponent(item.fileName))
                    var sha = SHA256()
                    do {
                        while let part = try reader.read(upToCount: 1024 * 1024), !part.isEmpty {
                            try Task.checkCancellation()
                            sha.update(data: part)
                        }
                        try reader.close()
                    } catch {
                        try? reader.close()
                        throw error
                    }
                    hash = sha.finalize().map { String(format: "%02x", $0) }.joined()
                    recovered[item.id] = hash
                }
                if hash == fingerprint { return (true, recovered) }
            }
            return (false, recovered)
        }.value
        if !comparison.1.isEmpty {
            var updated = books
            for index in updated.indices {
                if let hash = comparison.1[updated[index].id] {
                    updated[index].sha256 = hash
                    updated[index].fileSize = size
                }
            }
            if (try? save(updated)) != nil { books = updated }
        }
        if books.contains(where: { $0.fileType == ext && $0.fileSize == size && $0.sha256 == fingerprint }) {
            return .alreadyAdded
        }
        let id = UUID()
        let item = BookItem(id: id, title: title, fileName: "\(id.uuidString).\(ext)",
                            createdAt: Date(), fileSize: size, sha256: fingerprint)
        let destination = bookURL(item)
        try fm.moveItem(at: temp, to: destination)
        do {
            let updated = books + [item]
            try save(updated)
            books = updated
            manualOrder.append(item.id)
            defaults.set(manualOrder.map(\.uuidString), forKey: "Reader.shelfManualOrder")
            scanMetadata(for: item)
            return .added
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
    }

    func rename(_ book: BookItem, to title: String) throws {
        let newTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newTitle.isEmpty else { throw ReaderError.emptyTitle }
        guard let position = books.firstIndex(where: { $0.id == book.id }) else { return }
        var updated = books
        updated[position].title = newTitle
        try save(updated)
        books = updated
    }

    func remove(_ book: BookItem) throws {
        guard libraryReady else { throw CocoaError(.fileWriteNoPermission) }
        guard books.contains(where: { $0.id == book.id }) else { return }
        let updated = books.filter { $0.id != book.id }
        var assets = [bookURL(book), cacheURL(book)]
        if let cover = book.coverFileName { assets.append(directory.appendingPathComponent(cover)) }
        // EPUB 结构化缓存附着在 cache.txt 后缀，恢复时也必须连同原书移回。
        let cachePrefix = "\(book.id.uuidString).cache.txt."
        if let sidecars = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            assets += sidecars.filter { $0.lastPathComponent.hasPrefix(cachePrefix) }
        }
        try LibraryRecoveryManager.delete(book: book, id: book.id, assets: assets,
            replacing: books, with: updated, in: directory)
        books = updated
        refreshTrash()
        if playbackBookID == book.id {
            playbackSpeech.stop()
            playbackBookID = nil
            Task { @MainActor in
                ReaderLiveActivityCommandRouter.shared.unregister(bookID: book.id.uuidString)
                ReaderNowPlayingManager.shared.clear(bookID: book.id.uuidString)
            }
        }
        // 书籍相关 UserDefaults 与封面/缓存已保存在回收站；恢复时无需丢弃位置。
        if let cover = book.coverFileName { coverCache.removeObject(forKey: cover as NSString) }
        manualOrder.removeAll { $0 == book.id }
        defaults.set(manualOrder.map(\.uuidString), forKey: "Reader.shelfManualOrder")
        progressRefresh &+= 1
    }
}
