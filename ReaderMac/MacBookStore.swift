
import Foundation
import Combine
import CryptoKit

struct MacBook: Identifiable, LibraryBookRecord, Hashable, Sendable {
    let id: UUID
    let title: String
    let fileName: String
    let addedAt: Date

    // 可选字段兼容旧版 books.json
    var fileSize: Int64? = nil
    var sha256: String? = nil

    var fileType: String {
        (fileName as NSString).pathExtension.lowercased()
    }
}

@MainActor
final class MacBookStore: ObservableObject {
    @Published private(set) var books: [MacBook] = []
    @Published private(set) var isImporting = false
    @Published private(set) var importProgress = 0.0
    @Published private(set) var lastReadDates: [UUID: Date] = [:]

    var booksByRecentReading: [MacBook] {
        books.sorted { lhs, rhs in
            let left = lastReadDates[lhs.id] ?? .distantPast
            let right = lastReadDates[rhs.id] ?? .distantPast
            if left != right { return left > right }
            if lhs.addedAt != rhs.addedAt { return lhs.addedAt > rhs.addedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    // 阅读时间独立保存，避免与后台导入的书库索引事务互相覆盖。
    private var readingHistoryURL: URL {
        libraryURL.appendingPathComponent(".reading-history.json")
    }

    func markAsRead(_ id: UUID, at date: Date = Date()) {
        guard libraryReady, books.contains(where: { $0.id == id }) else { return }
        var updated = lastReadDates
        updated[id] = date
        do {
            try JSONEncoder().encode(updated).write(to: readingHistoryURL, options: .atomic)
            lastReadDates = updated
        } catch {
            showResult("阅读顺序保存失败：\(error.localizedDescription)", isError: true)
        }
    }

    struct OperationResult: Identifiable {
        let id = UUID()
        let message: String
        let isError: Bool
    }
    @Published private(set) var operationResult: OperationResult?
    private var resultDismissTask: Task<Void, Never>?

    func showResult(_ message: String, isError: Bool = false) {
        resultDismissTask?.cancel()
        let result = OperationResult(message: message, isError: isError)
        operationResult = result
        resultDismissTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(3)) }
            catch { return }
            guard self?.operationResult?.id == result.id else { return }
            self?.operationResult = nil
        }
    }
    private var libraryReady = false

    private let libraryURL: URL

    private var indexURL: URL {
        libraryURL.appendingPathComponent("books.json")
    }

    init(directory: URL? = nil) {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]

        libraryURL = directory ?? base
            .appendingPathComponent(
                "ReaderMac",
                isDirectory: true
            )
            .appendingPathComponent(
                "Books",
                isDirectory: true
            )

        do {
            try FileManager.default.createDirectory(
                at: libraryURL,
                withIntermediateDirectories: true
            )

            let result: LibraryRecoveryManager.LoadResult<MacBook> = try LibraryRecoveryManager.loadOrRecover(
                directory: libraryURL,
                recoverItem: { file, id in
                    let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                    return MacBook(id: id, title: "找回的书籍 · " + String(id.uuidString.prefix(8)),
                                   fileName: file.lastPathComponent, addedAt: Date(), fileSize: size)
                }
            )
            books = result.books
            if let data = try? Data(contentsOf: readingHistoryURL),
               let history = try? JSONDecoder().decode([UUID: Date].self, from: data) {
                lastReadDates = history
            }
            if let message = result.message { showResult(message) }
            libraryReady = true
        } catch {
            showResult("书库初始化失败，已禁止写入以保护原文件：\(error.localizedDescription)", isError: true)
        }
    }

    func url(for book: MacBook) -> URL {
        libraryURL.appendingPathComponent(book.fileName)
    }

    func importBooks(from urls: [URL]) {
        guard libraryReady else { showResult("书库未恢复，禁止导入覆盖", isError: true); return }
        guard !urls.isEmpty, !isImporting else {
            return
        }

        isImporting = true
        importProgress = 0

        let directory = libraryURL
        let snapshot = books

        let report: @Sendable (Double) -> Void = {
            [weak self] value in

            Task { @MainActor [weak self] in
                guard let self, self.isImporting else {
                    return
                }

                self.importProgress = value
            }
        }

        Task {
            let result = await Task.detached(
                priority: .userInitiated
            ) {
                MacBookImporter.run(
                    urls: urls,
                    existing: snapshot,
                    directory: directory,
                    progress: report
                )
            }.value

            books = result.books
            importProgress = 1
            isImporting = false

            var summary = "成功导入 \(result.added) 本，重复 \(result.duplicates) 本，失败 \(result.failures.count) 本"
            if !result.failures.isEmpty {
                summary += "\n" + result.failures.joined(separator: "\n")
            }
            showResult(summary, isError: !result.failures.isEmpty)
        }
    }

    func remove(_ book: MacBook) {
        guard libraryReady, !isImporting else { return }
        guard books.contains(where: { $0.id == book.id }) else { return }
        let updated = books.filter { $0.id != book.id }
        do {
            try LibraryRecoveryManager.delete(book: book, id: book.id, assets: [url(for: book)],
                replacing: books, with: updated, in: libraryURL, permanently: true)
            books = updated
            // 同步清理内存/磁盘解析快照，避免移除书籍后长期留下冗余缓存。
            if book.fileType == "epub" {
                let removedSource = url(for: book)
                Task { await MacEPUBService.shared.clearCache(for: removedSource) }
            }
            showResult("《\(book.title)》已永久删除")
        } catch { showResult("移除失败：\(error.localizedDescription)", isError: true) }
    }


}

// 单本本地文件导入上限 100 MiB；既检查源文件元数据，也检查真实复制字节数。
enum MacLocalImportLimit {
    static let maximumBytes: Int64 = 100 * 1024 * 1024

    static func validate(_ bytes: Int64) throws {
        guard bytes > 0 else {
            throw NSError(domain: "ReaderMac.Import", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "文件为空"])
        }
        guard bytes <= maximumBytes else {
            throw NSError(domain: "ReaderMac.Import", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "单本书籍最大 100 MB，超过限制无法导入"])
        }
    }
}

// MARK: - 后台导入工作器

private enum MacBookImporter {
    struct Outcome: Sendable {
        let books: [MacBook]
        let added: Int
        let duplicates: Int
        let failures: [String]
    }

    static func run(
        urls: [URL],
        existing: [MacBook],
        directory: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) -> Outcome {
        let fm = FileManager.default
        var books = existing
        var persistedBooks = existing
        var added = 0
        var duplicates = 0
        var failures: [String] = []

        let count = max(urls.count, 1)

        for (index, source) in urls.enumerated() {
            let granted =
                source.startAccessingSecurityScopedResource()

            defer {
                if granted {
                    source.stopAccessingSecurityScopedResource()
                }
            }

            do {
                let ext = source.pathExtension.lowercased()

                guard ["txt", "epub", "pdf"].contains(ext)
                else {
                    throw importError("不支持的文件格式")
                }

                if let size = fileSize(at: source) {
                    try MacLocalImportLimit.validate(size)
                }

                let tempURL = directory.appendingPathComponent(
                    UUID().uuidString + ".tmp"
                )

                defer {
                    try? fm.removeItem(at: tempURL)
                }

                // 复制同时计算指纹，仅读取来源文件一次。
                let copied = try copyAndHash(
                    source: source,
                    destination: tempURL,
                    progress: { fraction in
                        let totalProgress =
                            (Double(index) + fraction)
                            / Double(count)

                        progress(totalProgress)
                    }
                )

                guard copied.size > 0 else {
                    throw importError("文件为空")
                }

                var duplicate = false

                // 先用文件大小筛选，仅比较大小相同的书。
                for i in books.indices {
                    let oldURL = directory.appendingPathComponent(
                        books[i].fileName
                    )

                    guard fm.fileExists(atPath: oldURL.path)
                    else {
                        continue
                    }

                    let oldSize = books[i].fileSize
                        ?? fileSize(at: oldURL)

                    guard oldSize == copied.size else {
                        continue
                    }

                    let oldHash: String

                    if let saved = books[i].sha256 {
                        oldHash = saved
                    } else {
                        oldHash = try sha256(of: oldURL)
                        books[i].sha256 = oldHash
                        books[i].fileSize = oldSize
                    }

                    if oldHash == copied.hash {
                        duplicate = true
                        break
                    }
                }

                if duplicate {
                    duplicates += 1
                    continue
                }

                let id = UUID()
                let fileName = "\(id.uuidString).\(ext)"
                let destination = directory.appendingPathComponent(
                    fileName
                )

                try fm.moveItem(
                    at: tempURL,
                    to: destination
                )

                let book = MacBook(
                    id: id,
                    title: source
                        .deletingPathExtension()
                        .lastPathComponent,
                    fileName: fileName,
                    addedAt: Date(),
                    fileSize: copied.size,
                    sha256: copied.hash
                )

                // 保存索引成功后才正式承认导入。
                do {
                    let updated = books + [book]
                    try LibraryRecoveryManager.commitIndex(updated, replacing: persistedBooks, in: directory)
                    persistedBooks = updated
                    books = updated
                    added += 1
                } catch {
                    try? fm.removeItem(at: destination)
                    throw error
                }

            } catch {
                failures.append(
                    "\(source.lastPathComponent)："
                    + error.localizedDescription
                )
            }

            progress(
                Double(index + 1) / Double(count)
            )
        }

        // 将旧书籍首次计算出的指纹也持久化。
        do {
            try LibraryRecoveryManager.commitIndex(books, replacing: persistedBooks, in: directory)
        } catch {
            failures.append(
                "保存书库索引失败："
                + error.localizedDescription
            )
        }

        return Outcome(
            books: books,
            added: added,
            duplicates: duplicates,
            failures: failures
        )
    }

    private static func copyAndHash(
        source: URL,
        destination: URL,
        progress: (Double) -> Void
    ) throws -> (size: Int64, hash: String) {
        let fm = FileManager.default

        guard fm.createFile(
            atPath: destination.path,
            contents: nil
        ) else {
            throw importError("无法建立临时文件")
        }

        let input = try FileHandle(
            forReadingFrom: source
        )

        defer {
            try? input.close()
        }

        let output = try FileHandle(
            forWritingTo: destination
        )

        defer {
            try? output.close()
        }

        let totalSize = max(
            fileSize(at: source) ?? 0,
            1
        )

        var hash = SHA256()
        var totalBytes: Int64 = 0
        var lastReported = -1.0

        while let chunk = try input.read(
            upToCount: 1024 * 1024
        ), !chunk.isEmpty {
            let nextBytes = totalBytes + Int64(chunk.count)
            try MacLocalImportLimit.validate(nextBytes)
            try output.write(contentsOf: chunk)
            hash.update(data: chunk)

            totalBytes = nextBytes

            let fraction = min(
                1,
                Double(totalBytes) / Double(totalSize)
            )

            if fraction - lastReported >= 0.01 {
                progress(fraction)
                lastReported = fraction
            }
        }

        try MacLocalImportLimit.validate(totalBytes)
        try output.close()

        let digest = hash.finalize()
            .map { String(format: "%02x", $0) }
            .joined()

        progress(1)

        return (totalBytes, digest)
    }

    private static func sha256(
        of url: URL
    ) throws -> String {
        let handle = try FileHandle(
            forReadingFrom: url
        )

        defer {
            try? handle.close()
        }

        var hash = SHA256()

        while let chunk = try handle.read(
            upToCount: 1024 * 1024
        ), !chunk.isEmpty {
            hash.update(data: chunk)
        }

        return hash.finalize()
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func fileSize(
        at url: URL
    ) -> Int64? {
        let attributes = try? FileManager.default
            .attributesOfItem(atPath: url.path)

        return (
            attributes?[.size] as? NSNumber
        )?.int64Value
    }

    private static func importError(
        _ message: String
    ) -> NSError {
        NSError(
            domain: "ReaderMac.Import",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: message
            ]
        )
    }
}
