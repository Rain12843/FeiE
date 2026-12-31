import Foundation
import CryptoKit

/// Independent disk reader/writer queues; accepted pending writes have a byte bound.
/// clear() invalidates pending generations before its serialized disk deletion.
final class MacAzureAudioCache: @unchecked Sendable {
    static let shared = MacAzureAudioCache()
    static let voicePreviews: MacAzureAudioCache = {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return MacAzureAudioCache(directory: root.appendingPathComponent("ReaderMac/VoicePreviews/v1"),
                                  maximumBytes: 8 * 1024 * 1024)
    }()

    /// Check local audio before requesting credentials or contacting Azure.
    @MainActor
    func preview(region: String, voice: String, rate: Double, text: String,
                 synthesize: () async throws -> Data) async throws -> Data {
        let id = Self.identifier(region: region, voice: voice, rate: rate, text: text)
        if let hit = await load(id) {
            try Task.checkCancellation()
            return hit.wav
        }
        try Task.checkCancellation()
        let wav = try await synthesize()
        try Task.checkCancellation()
        enqueue(.init(wav: wav, timings: []), for: id)
        return wav
    }
    static func clearAll(narration: MacAzureAudioCache = .shared,
                         previews: MacAzureAudioCache = .voicePreviews) async throws {
        try await narration.clear()
        try await previews.clear()
    }

    private struct Timing: Codable { let location: Int; let length: Int; let time: Double }
    private struct Record: Codable { let version: Int; let wav: Data; let timings: [Timing] }
    private final class Box { let output: MacAzureSynthesisOutput; init(_ value: MacAzureSynthesisOutput) { output = value } }
    private let version = 1
    private let maximumBytes: Int64
    private let maximumItemBytes = 12 * 1024 * 1024
    private let maximumPendingBytes: Int
    private let lifetime: TimeInterval = 30 * 24 * 60 * 60
    private let folder: URL
    private let fileManager = FileManager.default
    private let writer = DispatchQueue(label: "ReaderMac.AudioCache.Write", qos: .utility)
    private let reader = DispatchQueue(label: "ReaderMac.AudioCache.Read", qos: .userInitiated)
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var pendingBytes = 0
    private let memory = NSCache<NSString, Box>()
    private let beforeWrite: (@Sendable () -> Void)?

    init(directory: URL? = nil, maximumBytes: Int64 = 384 * 1024 * 1024,
         maximumPendingBytes: Int = 16 * 1024 * 1024, beforeWrite: (@Sendable () -> Void)? = nil) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        folder = directory ?? caches.appendingPathComponent("ReaderMac/AzureSpeech/v1", isDirectory: true)
        self.maximumBytes = max(0, maximumBytes)
        self.maximumPendingBytes = max(0, maximumPendingBytes)
        self.beforeWrite = beforeWrite
        memory.totalCostLimit = 48 * 1024 * 1024
    }
    /// 文件名仅为 SHA-256 摘要。含音色、区域、速度、完整文字和版本，不使用书籍路径。
    static func identifier(region: String, voice: String, rate: Double, text: String) -> String {
        let seed = "mac-azure-wav-v2\u{0}\(region.lowercased())\u{0}\(voice)\u{0}\(Int((rate * 100).rounded()))\u{0}\(text)"
        let hash = SHA256.hash(data: Data(seed.utf8))
        return hash.map { String(format: "%02x", $0) }.joined()
    }


    private func validID(_ id: String) -> Bool { !id.isEmpty && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 } }
    private func path(_ id: String) -> URL { folder.appendingPathComponent(id + ".bin") }
    private func generation() -> UInt64 { lock.lock(); defer { lock.unlock() }; return epoch }
    private func current(_ token: UInt64) -> Bool { lock.lock(); defer { lock.unlock() }; return token == epoch }
    func load(_ id: String) async -> MacAzureSynthesisOutput? {
        guard validID(id) else { return nil }
        let token = generation()
        if let cached = memory.object(forKey: id as NSString), current(token) { return cached.output }
        return await withCheckedContinuation { continuation in
            reader.async {
                let output = self.readDisk(id)
                continuation.resume(returning: self.current(token) ? output : nil)
            }
        }
    }
    private func readDisk(_ id: String) -> MacAzureSynthesisOutput? {
        let url = path(id)
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber, size.intValue <= maximumItemBytes,
              let date = attrs[.modificationDate] as? Date, Date().timeIntervalSince(date) < lifetime,
              let bytes = try? Data(contentsOf: url), bytes.count <= maximumItemBytes,
              let record = try? PropertyListDecoder().decode(Record.self, from: bytes), record.version == version,
              record.wav.count > 44, record.wav.prefix(4) == Data("RIFF".utf8),
              record.wav.subdata(in: 8..<12) == Data("WAVE".utf8) else { return nil }
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return .init(wav: record.wav, timings: record.timings.map {
            .init(range: NSRange(location: $0.location, length: $0.length), startTime: $0.time)
        })
    }
    /// Returns without encoding, scanning the cache directory, or writing bytes.
    func enqueue(_ output: MacAzureSynthesisOutput, for id: String) { submit(output, id: id, completion: {}) }
    func store(_ output: MacAzureSynthesisOutput, for id: String) async {
        await withCheckedContinuation { continuation in submit(output, id: id) { continuation.resume() } }
    }
    private func submit(_ output: MacAzureSynthesisOutput, id: String, completion: @escaping @Sendable () -> Void) {
        let cost = output.wav.count + output.timings.count * 32
        guard validID(id), output.wav.count <= maximumItemBytes, cost <= maximumPendingBytes else { completion(); return }
        lock.lock()
        let token = epoch
        guard pendingBytes <= maximumPendingBytes - cost else { lock.unlock(); completion(); return }
        pendingBytes += cost
        let pending = Box(output)
        memory.setObject(pending, forKey: id as NSString, cost: cost)
        writer.async {
            if self.current(token) {
                self.beforeWrite?()
                if self.current(token) { self.writeDisk(output, id: id) }
            }
            self.lock.lock()
            self.pendingBytes -= cost
            if self.memory.object(forKey: id as NSString) === pending { self.memory.removeObject(forKey: id as NSString) }
            self.lock.unlock()
            completion()
        }
        lock.unlock()
    }
    private func writeDisk(_ output: MacAzureSynthesisOutput, id: String) {
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            let record = Record(version: version, wav: output.wav,
                timings: output.timings.map { Timing(location: $0.range.location, length: $0.range.length, time: $0.startTime) })
            let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
            let data = try encoder.encode(record)
            guard data.count <= maximumItemBytes, Int64(data.count) <= maximumBytes else { return }
            let destination = path(id)
            guard trim(to: maximumBytes - Int64(data.count), excluding: destination) <= maximumBytes - Int64(data.count) else { return }
            try data.write(to: destination, options: .atomic)
        } catch { /* Cache failure never fails playback. */ }
    }
    func clear() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock(); epoch &+= 1; memory.removeAllObjects()
            writer.async {
                do {
                    if self.fileManager.fileExists(atPath: self.folder.path) { try self.fileManager.removeItem(at: self.folder) }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
            lock.unlock()
        }
    }
    func flush() async { await withCheckedContinuation { c in writer.async { c.resume() } } }
    var queuedBytes: Int { lock.lock(); defer { lock.unlock() }; return pendingBytes }
    private func trim(to limit: Int64, excluding: URL) -> Int64 {
        guard let urls = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys:
            [.fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) else { return .max }
        var remaining: [(URL, Date, Int64)] = []
        var total: Int64 = 0
        for url in urls where url.pathExtension == "bin" && url != excluding {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return .max }
            let date = values.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(date) > lifetime, (try? fileManager.removeItem(at: url)) != nil { continue }
            let size = Int64(values.fileSize ?? 0); total += size; remaining.append((url,date,size))
        }
        for item in remaining.sorted(by: { $0.1 < $1.1 }) where total > limit {
            do { try fileManager.removeItem(at: item.0); total -= item.2 } catch { }
        }
        return total
    }
}
