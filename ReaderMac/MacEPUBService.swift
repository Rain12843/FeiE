import Foundation

/// 继续使用原 iOS 解析器的 Document 数据结构，避免 Mac/iOS UTF-16 坐标不一致。
/// EPUBParser.Document 只有 let 属性，解析完成后不可变更内部字段。
struct MacEPUBDocumentBox: @unchecked Sendable {
    let document: EPUBParser.Document
    var resources: MacEPUBResources? = nil
}

/// 书籍文件身份：路径相同但文件已修改时，缓存自动失效。
struct MacEPUBFileStamp: Codable, Hashable, Sendable {
    let size: Int64
    let modified: Double

    static func read(_ url: URL) throws -> Self {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let date = (attributes[.modificationDate] as? Date) ?? .distantPast
        return Self(size: size, modified: date.timeIntervalSince1970)
    }
}

/// 内存缓存 + 磁盘快照 + 正则缓存加速的 EPUB 服务。
/// iOS EPUBParser.swift 完全不需要改动。
actor MacEPUBService {
    static let shared = MacEPUBService()

    private struct Cached {
        let stamp: MacEPUBFileStamp
        let value: MacEPUBDocumentBox
    }

    private struct Request {
        let id: UUID
        let stamp: MacEPUBFileStamp
        let task: Task<MacEPUBDocumentBox, Error>
    }

    private var cache: [URL: Cached] = [:]
    private var recentKeys: [URL] = []
    private let maximumMemoryBooks = 2
    // 已经渲染的阅读页仍持有文档；服务层不再额外长期缓存超长正文。
    private let maximumCachedTextUTF16Units = 8_000_000
    private var activeRequests: [URL: Request] = [:]

    private init() {}

    func load(from url: URL) async throws -> MacEPUBDocumentBox {
        try Task.checkCancellation()
        let key = url.standardizedFileURL
        let stamp = try MacEPUBFileStamp.read(key)

        if let cached = cache[key], cached.stamp == stamp {
            touch(key)
            return MacEPUBDocumentBox(document: cached.value.document, resources: try MacEPUBResources.acquire(key))
        }
        cache.removeValue(forKey: key)
        recentKeys.removeAll { $0 == key }

        let request: Request
        if let existing = activeRequests[key], existing.stamp == stamp {
            request = existing
        } else {
            activeRequests[key]?.task.cancel()

            let task = Task.detached(priority: .userInitiated) {
                let started = ProcessInfo.processInfo.systemUptime
                let diskRevision = await MacEPUBDiskCache.shared.revisionToken()
                try Task.checkCancellation()
                let resources = try MacEPUBResources.acquire(key)
                if var saved = await MacEPUBDiskCache.shared.read(source: key, stamp: stamp) {
                    saved.resources = resources
                    print(String(format: "[ReaderMac] EPUB 磁盘缓存恢复 %.2f 秒", ProcessInfo.processInfo.systemUptime - started))
                    try Task.checkCancellation()
                    return saved
                }

                try Task.checkCancellation()
                // 只有 ReaderMac 调用加速解析器。原 iOS EPUBParser 从未修改。
                let document = try MacEPUBFastParser.readDocument(resources: resources)
                try Task.checkCancellation()
                let result = MacEPUBDocumentBox(document: document, resources: resources)
                print(String(format: "[ReaderMac] EPUB 首次完整解析 %.2f 秒", ProcessInfo.processInfo.systemUptime - started))

                // 快照编码/磁盘写入不阻塞首次显示，且不占用 UI 主线程。
                Task.detached(priority: .utility) {
                    await MacEPUBDiskCache.shared.write(result, source: key, stamp: stamp, revision: diskRevision)
                }
                return result
            }
            let newRequest = Request(id: UUID(), stamp: stamp, task: task)
            activeRequests[key] = newRequest
            request = newRequest
        }

        do {
            let box = try await request.task.value
            if activeRequests[key]?.id == request.id {
                activeRequests.removeValue(forKey: key)
                remember(box, for: key, stamp: stamp)
            }
            try Task.checkCancellation()
            return box
        } catch {
            if activeRequests[key]?.id == request.id {
                activeRequests.removeValue(forKey: key)
            }
            throw error
        }
    }

    private func touch(_ key: URL) {
        recentKeys.removeAll { $0 == key }
        recentKeys.append(key)
    }

    private func remember(_ box: MacEPUBDocumentBox, for key: URL, stamp: MacEPUBFileStamp) {
        guard box.document.text.utf16.count <= maximumCachedTextUTF16Units else {
            cache.removeValue(forKey: key)
            recentKeys.removeAll { $0 == key }
            return
        }
        cache[key] = Cached(stamp: stamp, value: MacEPUBDocumentBox(document: box.document))
        touch(key)
        while recentKeys.count > maximumMemoryBooks {
            let oldest = recentKeys.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }

    func clearCache(for url: URL) async {
        let key = url.standardizedFileURL
        cache.removeValue(forKey: key)
        recentKeys.removeAll { $0 == key }
        activeRequests.removeValue(forKey: key)?.task.cancel()
        await MacEPUBDiskCache.shared.remove(for: key)
    }

    func clearAllCache() async {
        cache.removeAll()
        recentKeys.removeAll()
        for request in activeRequests.values { request.task.cancel() }
        activeRequests.removeAll()
        await MacEPUBDiskCache.shared.removeAll()
    }

    func isCached(_ url: URL) -> Bool {
        cache[url.standardizedFileURL] != nil
    }
}
