import Foundation
import ZIPFoundation
import Darwin

/// A weak registry deduplicates active books without retaining their temporary
/// files. Each reader/parser/package owns a lease by retaining this object.
final class MacEPUBResources: @unchecked Sendable {
    private struct Key: Hashable {
        let url: URL
        let size: UInt64
        let modified: Date
        let inode: UInt64
    }
    private final class Weak {
        weak var value: MacEPUBResources?
        init(_ value: MacEPUBResources) { self.value = value }
    }
    private static let registryLock = NSLock()
    private static var registry: [Key: Weak] = [:]
    private static var swept = false

    static func acquire(_ source: URL) throws -> MacEPUBResources {
        let url = source.standardizedFileURL.resolvingSymlinksInPath()
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let key = Key(url: url, size: (attrs[.size] as? NSNumber)?.uint64Value ?? 0,
                      modified: attrs[.modificationDate] as? Date ?? .distantPast,
                      inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
        registryLock.lock(); defer { registryLock.unlock() }
        if !swept {
            cleanupAbandoned(in: FileManager.default.temporaryDirectory)
            swept = true
        }
        registry = registry.filter { $0.value.value != nil }
        if let value = registry[key]?.value { return value }
        let value = try MacEPUBResources(source: url)
        registry[key] = Weak(value)
        return value
    }

    /// Only old directories created by this owner are eligible. A process-held
    /// flock prevents deleting another window/process's live resource lease.
    static func cleanupAbandoned(in directory: URL, now: Date = Date()) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey]) else { return }
        for child in children where child.lastPathComponent.hasPrefix("ReaderMacEPUB-") {
            guard UUID(uuidString: String(child.lastPathComponent.dropFirst("ReaderMacEPUB-".count))) != nil,
                  let values = try? child.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let created = values.creationDate, now.timeIntervalSince(created) > 86_400 else { continue }
            let fd = open(child.appendingPathComponent(".lease").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { continue }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { try? fm.removeItem(at: child) }
            close(fd)
        }
    }

    private let leaseFD: Int32
    let root: URL
    let paths: [String]
    private let archive: Archive
    private let entriesByPath: [String: Entry]
    private let lock = NSRecursiveLock()
    private var extracted = Set<String>()
    private var publisherPrepared = false
    private(set) var extractionCount = 0

    private init(source: URL) throws {
        archive = try Archive(url: source, accessMode: .read, pathEncoding: nil)
        try EPUBResourceBudget().preflight(archive)
        // Archive[path] scans the ZIP directory from the beginning on every read.
        // Index once after preflight has rejected duplicate/unsafe paths.
        let entries = archive.filter { $0.type == .file }
        paths = entries.map(\.path)
        entriesByPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderMacEPUB-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        leaseFD = open(root.appendingPathComponent(".lease").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard leaseFD >= 0 else {
            try? FileManager.default.removeItem(at: root)
            throw CocoaError(.fileWriteUnknown)
        }
        guard flock(leaseFD, LOCK_EX | LOCK_NB) == 0 else {
            close(leaseFD)
            try? FileManager.default.removeItem(at: root)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
        close(leaseFD)
    }

    private func rawURL(_ path: String) -> URL {
        root.appendingPathComponent("raw", isDirectory: true).appendingPathComponent(path)
    }

    /// Decompress each entry only once. Parsing reads original bytes; WebKit's
    /// CSP/encoding rewrite lives in a separate, shared render directory.
    func data(_ path: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        try Task.checkCancellation()
        guard let entry = entriesByPath[path] else { return nil }
        let target = rawURL(path)
        if extracted.contains(path) { return try Data(contentsOf: target) }
        let bytes = try EPUBResourceBudget().extract(entry, from: archive)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: target, options: .atomic)
        extracted.insert(path)
        extractionCount += 1
        return bytes
    }

    func publisherRoot(transformHTML: (Data) throws -> Data) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        let render = root.appendingPathComponent("render", isDirectory: true)
        if publisherPrepared { return render }
        let budget = EPUBResourceBudget()
        do {
            for path in paths {
                try budget.check()
                guard let bytes = try data(path) else { continue }
                let target = render.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if ["xhtml", "html", "htm"].contains(target.pathExtension.lowercased()) {
                    try transformHTML(bytes).write(to: target, options: .atomic)
                } else {
                    // Hard links share resource bytes without duplicating disk I/O.
                    try FileManager.default.linkItem(at: rawURL(path), to: target)
                }
            }
            publisherPrepared = true
            return render
        } catch {
            try? FileManager.default.removeItem(at: render)
            throw error
        }
    }
}
