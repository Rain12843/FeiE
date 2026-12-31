import Foundation

protocol LibraryBookRecord: Codable {
    var id: UUID { get }
    var fileName: String { get }
}

/// 书库恢复与站内回收站。原始损坏索引先转移保全，绝不直接覆盖。
enum LibraryRecoveryManager {
    struct LoadResult<Item> {
        let books: [Item]
        let message: String?
    }

    struct TrashEntry<Item: Codable>: Codable, Identifiable {
        let id: UUID
        let book: Item
        let removedAt: Date
        let filenames: [String]
    }

    enum RecoveryError: LocalizedError {
        case unsafeFilename
        case assetConflict(String)
        case missingAsset(String)
        case invalidManifest, staleIndex, pendingOperation
        var errorDescription: String? {
            switch self {
            case .unsafeFilename: return "检测到不安全的书籍文件名，操作已中止"
            case .assetConflict(let name): return "文件 \(name) 已存在，为避免覆盖已取消恢复"
            case .missingAsset(let name): return "回收站中的文件 \(name) 已丢失"
            case .staleIndex: return "书库已被其他窗口修改，请重新启动应用后重试"
            case .pendingOperation: return "书库有未完成的操作，请重新启动以恢复；原文件已保留"
            case .invalidManifest: return "回收站记录已损坏，未删除任何文件"
            }
        }
    }

    private static let extensions: Set<String> = ["epub", "pdf", "txt"]
    private static let trashDirectoryName = ".ReaderTrash"

    static func loadOrRecover<Item: LibraryBookRecord>(
        directory: URL,
        recoverItem: (URL, UUID) -> Item
    ) throws -> LoadResult<Item> {
        storageLock.lock(); defer { storageLock.unlock() }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let recoveredTransaction = try recoverPending(in: directory)
        let index = directory.appendingPathComponent("books.json")
        if fm.fileExists(atPath: index.path) {
            let data = try Data(contentsOf: index)
            // Only decoding failures enter corrupt-index recovery. A failed asset
            // reconciliation must never be mistaken for malformed JSON.
            if let decoded = try? JSONDecoder().decode([Item].self, from: data) {
                let reconciled = try reconcileLegacy(decoded, directory: directory, recoverItem: recoverItem)
                return LoadResult(books: reconciled.books,
                    message: reconciled.message ?? (recoveredTransaction ? "已恢复上次中断的书库操作。" : nil))
            } else {
                let recovery = directory.appendingPathComponent("ReaderRecovery", isDirectory: true)
                try fm.createDirectory(at: recovery, withIntermediateDirectories: true)
                let stamp = UUID().uuidString
                let preserved = recovery.appendingPathComponent("books-corrupt-\(stamp).json")
                // 先拷贝/验证，再移动原件。失败时保持 books.json 原样，调用方禁止写入。
                try fm.copyItem(at: index, to: preserved)
                let verified = try Data(contentsOf: preserved)
                guard verified == data else { throw CocoaError(.fileReadCorruptFile) }
                let rebuilt = try scan(directory: directory, recoverItem: recoverItem)
                let encoded = try JSONEncoder().encode(rebuilt)
                let staged = recovery.appendingPathComponent("books-rebuilt-\(stamp).json")
                try encoded.write(to: staged, options: .atomic)
                // 将旧索引移动到保全目录，而不是将新索引覆盖在旧索引上。
                let original = recovery.appendingPathComponent("books-original-\(stamp).json")
                try fm.moveItem(at: index, to: original)
                do {
                    try fm.moveItem(at: staged, to: index)
                } catch {
                    // 写入失败时恢复原索引供后续诊断，切勿把空书库当正常书库。
                    try? fm.moveItem(at: original, to: index)
                    throw error
                }
                return LoadResult(
                    books: rebuilt,
                    message: "检测到书库索引损坏，已保留两份原索引于 ReaderRecovery，并从 Books 文件夹找回 \(rebuilt.count) 本书。恢复后的书名可能需要重新编辑。"
                )
            }
        }
        // 索引缺失但书籍仍在：不能将旧文件当作空书库丢弃。
        let rebuilt = try scan(directory: directory, recoverItem: recoverItem)
        if !rebuilt.isEmpty {
            try JSONEncoder().encode(rebuilt).write(to: index, options: .atomic)
        }
        return LoadResult(books: rebuilt, message: rebuilt.isEmpty ? nil : "已从 Books 文件夹重建 \(rebuilt.count) 本书的索引。")
    }

    private static func scan<Item>(directory: URL, recoverItem: (URL, UUID) -> Item) throws -> [Item] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        )
        return urls.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
            guard extensions.contains(url.pathExtension.lowercased()),
                  !url.lastPathComponent.lowercased().hasSuffix(".cache.txt"),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
            // UUID.ext 沿用原 ID；历史命名在本次重建时分配并持久化新 ID。
            let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) ?? UUID()
            return recoverItem(url, id)
        }
    }

    static func trashEntries<Item: Codable>(in directory: URL, as type: Item.Type) -> [TrashEntry<Item>] {
        let root = directory.appendingPathComponent(trashDirectoryName, isDirectory: true)
        guard let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        return folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("record.json")) else { return nil }
            return try? JSONDecoder().decode(TrashEntry<Item>.self, from: data)
        }.sorted { $0.removedAt > $1.removedAt }
    }

    @discardableResult
    static func moveToTrash<Item: Codable>(
        book: Item, id: UUID, assets: [URL], directory: URL
    ) throws -> TrashEntry<Item> {
        let fm = FileManager.default
        let root = directory.appendingPathComponent(trashDirectoryName, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let entryID = UUID()
        let folder = root.appendingPathComponent(entryID.uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let existing = assets.filter { fm.fileExists(atPath: $0.path) }
        let names = try existing.map { url -> String in
            guard url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
                  safe(url.lastPathComponent) else { throw RecoveryError.unsafeFilename }
            return url.lastPathComponent
        }
        let entry = TrashEntry(id: entryID, book: book, removedAt: Date(), filenames: names)
        try JSONEncoder().encode(entry).write(to: folder.appendingPathComponent("record.json"), options: .atomic)
        var moved: [String] = []
        do {
            for name in names {
                try fm.moveItem(at: directory.appendingPathComponent(name), to: folder.appendingPathComponent(name))
                moved.append(name)
            }
        } catch {
            var rollbackSucceeded = true
            for name in moved.reversed() {
                do { try fm.moveItem(at: folder.appendingPathComponent(name), to: directory.appendingPathComponent(name)) }
                catch { rollbackSucceeded = false }
            }
            // Failed rollback leaves the manifest and remaining originals recoverable.
            if rollbackSucceeded { try? fm.removeItem(at: folder) }
            throw error
        }
        return entry
    }

    static func restore<Item: Codable>(_ entry: TrashEntry<Item>, in directory: URL) throws {
        let fm = FileManager.default
        let folder = directory.appendingPathComponent(trashDirectoryName).appendingPathComponent(entry.id.uuidString)
        guard fm.fileExists(atPath: folder.appendingPathComponent("record.json").path) else { throw RecoveryError.invalidManifest }
        for name in entry.filenames {
            guard safe(name) else { throw RecoveryError.unsafeFilename }
            guard fm.fileExists(atPath: folder.appendingPathComponent(name).path) else { throw RecoveryError.missingAsset(name) }
            guard !fm.fileExists(atPath: directory.appendingPathComponent(name).path) else { throw RecoveryError.assetConflict(name) }
        }
        var moved: [String] = []
        do {
            for name in entry.filenames {
                try fm.moveItem(at: folder.appendingPathComponent(name), to: directory.appendingPathComponent(name))
                moved.append(name)
            }
        } catch {
            for name in moved.reversed() {
                try? fm.moveItem(at: directory.appendingPathComponent(name), to: folder.appendingPathComponent(name))
            }
            throw error
        }
        try? fm.removeItem(at: folder)
    }

    static func permanentlyDelete<Item: Codable>(_ entry: TrashEntry<Item>, in directory: URL) throws {
        storageLock.lock(); defer { storageLock.unlock() }
        guard !hasPendingOperation(in: directory) else { throw RecoveryError.pendingOperation }
        let folder = directory.appendingPathComponent(trashDirectoryName).appendingPathComponent(entry.id.uuidString)
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("record.json").path) else { throw RecoveryError.invalidManifest }
        try FileManager.default.removeItem(at: folder)
    }

    // One process-wide serialization boundary covers foreground edits and the
    // detached importer. Expected-index checks reject other stale store instances.
    private static let storageLock = NSRecursiveLock()
    private static let journalName = ".ReaderOperation.json"

    enum Checkpoint: Equatable { case prepared, moved(Int), indexCommitted, filesRemoved }
    private struct Operation: Codable {
        let restoring: Bool
        var permanently: Bool? = nil // 缺省兼容旧版本事务日志。
        let entryID: UUID
        let filenames: [String]
        let manifest: Data
        let before: Data
        let after: Data
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func hasPendingOperation(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(journalName).path)
    }

    private static func checkIndex<Item: Codable>(_ expected: [Item], in directory: URL) throws {
        guard !hasPendingOperation(in: directory) else { throw RecoveryError.pendingOperation }
        let path = directory.appendingPathComponent("books.json")
        let current: [Item]
        if FileManager.default.fileExists(atPath: path.path) {
            current = try JSONDecoder().decode([Item].self, from: Data(contentsOf: path))
        } else { current = [] }
        guard try encode(current) == encode(expected) else { throw RecoveryError.staleIndex }
    }

    static func commitIndex<Item: Codable>(_ items: [Item], replacing expected: [Item], in directory: URL) throws {
        storageLock.lock(); defer { storageLock.unlock() }
        try checkIndex(expected, in: directory)
        try encode(items).write(to: directory.appendingPathComponent("books.json"), options: .atomic)
    }

    static func delete<Item: Codable>(book: Item, id: UUID, assets: [URL],
        replacing before: [Item], with after: [Item], in directory: URL, permanently: Bool = false,
        checkpoint: (Checkpoint) throws -> Void = { _ in }) throws {
        storageLock.lock(); defer { storageLock.unlock() }
        try checkIndex(before, in: directory)
        let fm = FileManager.default
        let names = try assets.filter { fm.fileExists(atPath: $0.path) }.map { url -> String in
            guard url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
                  safe(url.lastPathComponent) else { throw RecoveryError.unsafeFilename }
            return url.lastPathComponent
        }
        let entry = TrashEntry(id: UUID(), book: book, removedAt: Date(), filenames: Array(Set(names)).sorted())
        let operation = Operation(restoring: false, permanently: permanently, entryID: entry.id, filenames: entry.filenames,
            manifest: try encode(entry), before: try encode(before), after: try encode(after))
        try begin(operation, in: directory, checkpoint: checkpoint)
    }

    static func restore<Item: Codable>(_ entry: TrashEntry<Item>, replacing before: [Item],
        with after: [Item], in directory: URL,
        checkpoint: (Checkpoint) throws -> Void = { _ in }) throws {
        storageLock.lock(); defer { storageLock.unlock() }
        try checkIndex(before, in: directory)
        let folder = directory.appendingPathComponent(trashDirectoryName).appendingPathComponent(entry.id.uuidString)
        let stored = try JSONDecoder().decode(TrashEntry<Item>.self, from: Data(contentsOf: folder.appendingPathComponent("record.json")))
        guard try encode(stored) == encode(entry) else { throw RecoveryError.invalidManifest }
        for name in entry.filenames {
            guard safe(name) else { throw RecoveryError.unsafeFilename }
            let source = folder.appendingPathComponent(name), target = directory.appendingPathComponent(name)
            // A previous version may already have moved some assets back.
            guard FileManager.default.fileExists(atPath: source.path) || FileManager.default.fileExists(atPath: target.path)
                else { throw RecoveryError.missingAsset(name) }
            guard !(FileManager.default.fileExists(atPath: source.path) && FileManager.default.fileExists(atPath: target.path))
                else { throw RecoveryError.assetConflict(name) }
        }
        let operation = Operation(restoring: true, entryID: entry.id, filenames: entry.filenames,
            manifest: try encode(entry), before: try encode(before), after: try encode(after))
        try begin(operation, in: directory, checkpoint: checkpoint)
    }

    private static func begin(_ operation: Operation, in directory: URL,
        checkpoint: (Checkpoint) throws -> Void) throws {
        // Durable intent precedes every file move. Failures retain both originals
        // and journal; subsequent writes are blocked until replay succeeds.
        try encode(operation).write(to: directory.appendingPathComponent(journalName), options: .atomic)
        try checkpoint(.prepared)
        try finish(operation, in: directory, checkpoint: checkpoint)
    }

    @discardableResult
    private static func recoverPending(in directory: URL) throws -> Bool {
        let journal = directory.appendingPathComponent(journalName)
        guard FileManager.default.fileExists(atPath: journal.path) else { return false }
        let operation = try JSONDecoder().decode(Operation.self, from: Data(contentsOf: journal))
        try finish(operation, in: directory, checkpoint: { _ in })
        return true
    }

    private static func finish(_ operation: Operation, in directory: URL,
        checkpoint: (Checkpoint) throws -> Void) throws {
        let fm = FileManager.default
        let index = directory.appendingPathComponent("books.json")
        // Never overwrite an index changed by an external writer during recovery.
        let current = fm.fileExists(atPath: index.path) ? try Data(contentsOf: index) : Data("[]".utf8)
        func normalized(_ bytes: Data) throws -> Data {
            try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: bytes), options: [.sortedKeys])
        }
        guard try normalized(current) == normalized(operation.before) || normalized(current) == normalized(operation.after)
            else { throw RecoveryError.staleIndex }
        guard operation.filenames.allSatisfy(safe), Set(operation.filenames).count == operation.filenames.count
            else { throw RecoveryError.invalidManifest }
        let folder = directory.appendingPathComponent(trashDirectoryName).appendingPathComponent(operation.entryID.uuidString)
        // 索引提交后只重试清理；文件可能已在上次退出前删除。
        if operation.permanently == true, !operation.restoring,
           try normalized(current) == normalized(operation.after) {
            if fm.fileExists(atPath: folder.path) { try fm.removeItem(at: folder) }
            try fm.removeItem(at: directory.appendingPathComponent(journalName))
            return
        }
        if !operation.restoring {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try operation.manifest.write(to: folder.appendingPathComponent("record.json"), options: .atomic)
        }
        for (offset, name) in operation.filenames.enumerated() {
            let libraryFile = directory.appendingPathComponent(name), trashFile = folder.appendingPathComponent(name)
            let source = operation.restoring ? trashFile : libraryFile
            let target = operation.restoring ? libraryFile : trashFile
            let sourceExists = fm.fileExists(atPath: source.path), targetExists = fm.fileExists(atPath: target.path)
            if sourceExists {
                guard !targetExists else { throw RecoveryError.assetConflict(name) }
                try fm.moveItem(at: source, to: target)
            } else if !targetExists { throw RecoveryError.missingAsset(name) }
            try checkpoint(.moved(offset))
        }
        try operation.after.write(to: index, options: .atomic)
        try checkpoint(.indexCommitted)
        if operation.restoring || operation.permanently == true {
            if fm.fileExists(atPath: folder.path) { try fm.removeItem(at: folder) }
            try checkpoint(.filesRemoved)
        }
        try fm.removeItem(at: directory.appendingPathComponent(journalName))
    }

    private static func reconcileLegacy<Item: LibraryBookRecord>(_ items: [Item], directory: URL,
        recoverItem: (URL, UUID) -> Item) throws -> LoadResult<Item> {
        let fm = FileManager.default
        var repaired = false
        // In pre-journal versions, a valid index could reference assets already
        // moved to trash. Preserve its metadata and roll that unfinished removal back.
        for entry in trashEntries(in: directory, as: Item.self) where items.contains(where: { $0.id == entry.book.id }) {
            let folder = directory.appendingPathComponent(trashDirectoryName).appendingPathComponent(entry.id.uuidString)
            guard entry.filenames.allSatisfy(safe) else { throw RecoveryError.unsafeFilename }
            let missing = entry.filenames.filter { !fm.fileExists(atPath: directory.appendingPathComponent($0).path) }
            guard !missing.isEmpty else { continue }
            for name in missing {
                guard fm.fileExists(atPath: folder.appendingPathComponent(name).path) else { throw RecoveryError.missingAsset(name) }
            }
            for name in missing { try fm.moveItem(at: folder.appendingPathComponent(name), to: directory.appendingPathComponent(name)) }
            // Do not delete conflicting originals left in the trash folder.
            if entry.filenames.allSatisfy({ !fm.fileExists(atPath: folder.appendingPathComponent($0).path) }) {
                try fm.removeItem(at: folder)
            }
            repaired = true
        }
        var result = items
        let known = Set(items.map(\.fileName))
        for item in try scan(directory: directory, recoverItem: recoverItem) where !known.contains(item.fileName) {
            // An orphan with an existing ID is ambiguous; preserve it for manual recovery.
            if !result.contains(where: { $0.id == item.id }) { result.append(item); repaired = true }
        }
        if repaired { try encode(result).write(to: directory.appendingPathComponent("books.json"), options: .atomic) }
        let missing = result.contains { !safe($0.fileName) || !fm.fileExists(atPath: directory.appendingPathComponent($0.fileName).path) }
        return LoadResult(books: result, message: missing ? "部分书籍原文件缺失，已保留索引，请从备份重新导入。" : (repaired ? "已修复中断的书库操作并找回未索引文件。" : nil))
    }

    private static func safe(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
    }
}
