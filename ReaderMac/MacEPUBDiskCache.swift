import Foundation
import CryptoKit

/// Derived snapshots only. Serialization keeps eviction and writes within one budget;
/// revision tokens prevent work started before a clear from repopulating the cache.
actor MacEPUBDiskCache {
    static let shared = MacEPUBDiskCache()
    static let version = 4
    private struct Snapshot: Codable {
        let version: Int
        let stamp: MacEPUBFileStamp
        let document: EPUBParser.Document
    }
    private let directory: URL
    private let legacyDirectory: URL?
    private let maximumBytes: Int
    private let maximumItemBytes: Int
    private let lifetime: TimeInterval
    private let fm = FileManager.default
    private var revision: UInt64 = 0
    private var prepared = false

    init(directory: URL? = nil, legacyDirectory: URL? = nil,
         maximumBytes: Int = 256 * 1024 * 1024,
         maximumItemBytes: Int = 64 * 1024 * 1024,
         lifetime: TimeInterval = 30 * 86400) {
        self.directory = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ReaderMac/EPUBParsedCache", isDirectory: true)
        self.legacyDirectory = legacyDirectory ?? (directory == nil ? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ReaderMac/EPUBParsedCache", isDirectory: true) : nil)
        self.maximumBytes = max(0, maximumBytes)
        self.maximumItemBytes = max(0, maximumItemBytes)
        self.lifetime = max(0, lifetime)
    }
    func revisionToken() -> UInt64 { revision }
    private func prepare() throws {
        guard !prepared else { return }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        // Old snapshots are reproducible, not library content or reading positions.
        // Retire only the former cache directory; never its Application Support parent.
        if let legacyDirectory, legacyDirectory.standardizedFileURL != directory.standardizedFileURL,
           fm.fileExists(atPath: legacyDirectory.path) {
            try fm.removeItem(at: legacyDirectory)
        }
        _ = try trim(to: maximumBytes, excluding: nil)
        prepared = true
    }
    func cacheURL(for source: URL) -> URL {
        let hash = SHA256.hash(data: Data(source.standardizedFileURL.path.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash + ".plist")
    }
    func read(source: URL, stamp: MacEPUBFileStamp) -> MacEPUBDocumentBox? {
        do {
            try prepare()
            let path = cacheURL(for: source)
            let attributes = try path.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                  let size = attributes.fileSize, size <= min(maximumItemBytes, maximumBytes),
                  let date = attributes.contentModificationDate, Date().timeIntervalSince(date) < lifetime else {
                try? fm.removeItem(at: path); return nil
            }
            let bytes = try Data(contentsOf: path)
            guard bytes.count <= maximumItemBytes,
                  let snapshot = try? PropertyListDecoder().decode(Snapshot.self, from: bytes),
                  snapshot.version == Self.version, snapshot.stamp == stamp else {
                try? fm.removeItem(at: path); return nil
            }
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
            return MacEPUBDocumentBox(document: snapshot.document)
        } catch { return nil }
    }
    func write(_ box: MacEPUBDocumentBox, source: URL, stamp: MacEPUBFileStamp, revision token: UInt64) {
        guard token == revision, (try? MacEPUBFileStamp.read(source)) == stamp,
              box.document.text.utf8.count <= maximumItemBytes else { return }
        do {
            try prepare()
            let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
            let bytes = try encoder.encode(Snapshot(version: Self.version, stamp: stamp, document: box.document))
            guard bytes.count <= min(maximumItemBytes, maximumBytes),
                  (try? MacEPUBFileStamp.read(source)) == stamp else { return }
            let path = cacheURL(for: source)
            guard try trim(to: maximumBytes - bytes.count, excluding: path) <= maximumBytes - bytes.count else { return }
            try bytes.write(to: path, options: .atomic)
        } catch { /* A disposable cache must not prevent reading. */ }
    }
    func remove(for source: URL) {
        revision &+= 1
        try? prepare()
        try? fm.removeItem(at: cacheURL(for: source))
    }
    func removeAll() {
        revision &+= 1
        try? fm.removeItem(at: directory)
        if let legacyDirectory, legacyDirectory.standardizedFileURL != directory.standardizedFileURL {
            try? fm.removeItem(at: legacyDirectory)
        }
        prepared = false
    }
    private func trim(to budget: Int, excluding: URL?) throws -> Int {
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys:
            [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
        var total = 0
        var candidates: [(URL, Date, Int)] = []
        for url in files where url.pathExtension == "plist" && url != excluding {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
            let date = values.contentModificationDate ?? .distantPast
            let size = values.fileSize ?? 0
            if values.isRegularFile != true || values.isSymbolicLink == true || size > maximumItemBytes || Date().timeIntervalSince(date) >= lifetime {
                try fm.removeItem(at: url); continue
            }
            total += size; candidates.append((url, date, size))
        }
        for (url, _, size) in candidates.sorted(by: { $0.1 < $1.1 }) where total > budget {
            try fm.removeItem(at: url); total -= size
        }
        return total
    }
}
