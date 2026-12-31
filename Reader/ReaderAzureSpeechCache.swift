import Foundation
import CryptoKit
import Compression
import MicrosoftCognitiveServicesSpeech

/// The choice is stored per device. Each synthesis request captures its rate
/// before starting so asynchronous callbacks cannot accidentally change format.
/// The SDK is asked for native PCM at 24 or 48 kHz (no client-side resampling).
enum ReaderSpeechAudioFormat {
    static let preferenceKey = "Reader.azurePCMRate"
    static let defaultRate = 24_000
    static let cacheVersion = 4  // V4 stores the actual PCM sample rate.
    static let bytesPerSample = 2
    static var sampleRate: Int {
        UserDefaults.standard.integer(forKey: preferenceKey) == 48_000 ? 48_000 : 24_000
    }
    static func isSupported(_ rate: Int) -> Bool { rate == 24_000 || rate == 48_000 }
}

/// Preserves 16-bit sample boundaries across arbitrary Speech SDK writes.
/// The SDK does not promise its callbacks end on a sample or buffer boundary.
struct ReaderPCMChunkAssembler {
    let chunkBytes: Int
    private(set) var pending = Data()
    init(sampleRate: Int = ReaderSpeechAudioFormat.sampleRate, milliseconds: Int = 80) {
        chunkBytes = max(2, sampleRate * milliseconds / 1000 * 2)
    }
    mutating func append(_ data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        // `pending` is always smaller than one block. The previous version
        // appended the entire SDK callback and removed its prefix repeatedly.
        // For a multi-megabyte 48-kHz burst that caused O(n²) copying on the
        // high-priority audio feeding queue, starving the player of CPU time.
        var result: [Data] = []
        var cursor = data.startIndex
        if !pending.isEmpty {
            let needed = chunkBytes - pending.count
            let available = data.distance(from: cursor, to: data.endIndex)
            let count = min(needed, available)
            let next = data.index(cursor, offsetBy: count)
            pending.append(contentsOf: data[cursor..<next])
            cursor = next
            if pending.count == chunkBytes {
                result.append(pending)
                pending = Data()
            }
        }
        while data.distance(from: cursor, to: data.endIndex) >= chunkBytes {
            let next = data.index(cursor, offsetBy: chunkBytes)
            result.append(Data(data[cursor..<next]))
            cursor = next
        }
        if cursor < data.endIndex { pending.append(contentsOf: data[cursor..<data.endIndex]) }
        return result
    }
    mutating func finish() -> Data? {
        let alignedBytes = pending.count - pending.count % 2
        let remainder = alignedBytes > 0 ? Data(pending.prefix(alignedBytes)) : nil
        pending.removeAll(keepingCapacity: false)
        return remainder
    }
}

/// Audio and its WordBoundary marks always refer to the unmodified synthesis timeline.
struct ReaderCachedSpeech: Codable, Sendable {
    struct Mark: Codable, Sendable {
        let time: Double
        let position: Int // UTF-16 offset relative to the synthesized text
    }
    let version: Int
    let createdAt: Date
    let marks: [Mark]
    let pcm: Data
    let sampleRate: Int
    init(version: Int, createdAt: Date, marks: [Mark], pcm: Data,
         sampleRate: Int = ReaderSpeechAudioFormat.sampleRate) {
        self.version = version
        self.createdAt = createdAt
        var previousTime = -Double.infinity
        var previousPosition = -1
        self.marks = marks.filter { mark in
            guard mark.time.isFinite, mark.time >= 0, mark.position >= 0,
                  mark.time >= previousTime, mark.position >= previousPosition else { return false }
            previousTime = mark.time
            previousPosition = mark.position
            return true
        }
        self.pcm = pcm
        self.sampleRate = sampleRate
    }
    var duration: Double { Double(pcm.count) / Double(sampleRate * ReaderSpeechAudioFormat.bytesPerSample) }

    /// Upper-bound search over the monotonic UTF-16 index, O(log n).
    func markIndex(atOrBefore position: Int) -> Int? {
        var low = 0
        var high = marks.count
        while low < high {
            let middle = low + (high - low) / 2
            if marks[middle].position <= position { low = middle + 1 }
            else { high = middle }
        }
        return low > 0 ? low - 1 : nil
    }

    // Old V3 recordings used 48-kHz PCM but did not serialize sampleRate.
    // This fallback is for legacy test fixtures only; the V4 disk cache
    // rejects older versions and therefore never treats them as a valid hit.
    private enum CodingKeys: String, CodingKey {
        case version, createdAt, marks, pcm, sampleRate
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .version)
        let sampleRate: Int
        if let explicitRate = try values.decodeIfPresent(Int.self, forKey: .sampleRate) {
            sampleRate = explicitRate
        } else if version <= 3 {
            sampleRate = 48_000
        } else {
            throw DecodingError.keyNotFound(CodingKeys.sampleRate,
                .init(codingPath: values.codingPath, debugDescription: "缺少 PCM 采样率"))
        }
        guard ReaderSpeechAudioFormat.isSupported(sampleRate) else {
            throw DecodingError.dataCorruptedError(forKey: .sampleRate, in: values,
                debugDescription: "不支持的采样率")
        }
        self.init(version: version,
            createdAt: try values.decode(Date.self, forKey: .createdAt),
            marks: try values.decode([Mark].self, forKey: .marks),
            pcm: try values.decode(Data.self, forKey: .pcm), sampleRate: sampleRate)
    }
}

/// A serial boundary mapper is shared by live streams, disk replay and prefetch.
/// A mismatched SSML offset must never cause a jump to repeated text much later in the book.
struct ReaderSpeechMarkMapper {
    private var mapper: SpeechXMLBoundaryMapper
    init(text: String, prefixLength: Int) {
        mapper = SpeechXMLBoundaryMapper(text: text, prefixLength: prefixLength)
    }
    mutating func accept(raw: Int, ticks: UInt, spoken: String) -> ReaderCachedSpeech.Mark? {
        let time = Double(ticks) / 10_000_000.0
        guard let range = mapper.accept(raw: raw, time: time, spoken: spoken) else { return nil }
        return .init(time: time, position: range.location)
    }
}

/// All SDK stream callbacks can arrive on arbitrary threads; capture snapshots are immutable.
final class ReaderSpeechCapture {
    private let sampleRate: Int
    init(sampleRate: Int) { self.sampleRate = sampleRate }
    private struct RawMark {
        let raw: Int
        let ticks: UInt
        let word: String
    }
    private let lock = NSLock()
    private var bytes = Data()
    private var rawMarks: [RawMark] = []
    func append(_ data: Data) {
        lock.lock(); bytes.append(data); lock.unlock()
    }
    func mark(raw: UInt, ticks: UInt, text: String) {
        lock.lock()
        rawMarks.append(RawMark(raw: Int(clamping: raw), ticks: ticks, word: text))
        lock.unlock()
    }
    func finish(text: String, ssmlPrefix: Int) -> ReaderCachedSpeech? {
        lock.lock()
        let audio = bytes
        let events = rawMarks
        lock.unlock()
        guard audio.count >= 960, audio.count.isMultiple(of: 2) else { return nil }
        var mapper = ReaderSpeechMarkMapper(text: text, prefixLength: ssmlPrefix)
        var mapped: [ReaderCachedSpeech.Mark] = []
        for event in events {
            if let mark = mapper.accept(raw: event.raw, ticks: event.ticks, spoken: event.word) {
                mapped.append(mark)
            }
        }
        return ReaderCachedSpeech(version: ReaderSpeechAudioFormat.cacheVersion, createdAt: Date(),
                                  marks: mapped, pcm: audio, sampleRate: sampleRate)
    }
}

/// Disk-only envelope. PCM remains bit-exact; incompressible samples stay raw.
/// Decode output is bounded before allocating, and legacy V4 plist files still load.
enum ReaderSpeechStorage {
    private struct Record: Codable {
        let storageVersion: Int
        let version: Int
        let createdAt: Date
        let marks: [ReaderCachedSpeech.Mark]
        let sampleRate: Int
        let byteCount: Int
        let compressed: Bool
        let checksum: Data
        let payload: Data
    }
    static let maximumPCMBytes = 48 * 1024 * 1024
    static func encode(_ audio: ReaderCachedSpeech) throws -> Data {
        let raw = audio.pcm
        guard !raw.isEmpty, raw.count <= maximumPCMBytes, raw.count.isMultiple(of: 2) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        var packed = Data(count: raw.count)
        let written = packed.withUnsafeMutableBytes { destination in
            raw.withUnsafeBytes { source in
                compression_encode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, raw.count,
                    source.bindMemory(to: UInt8.self).baseAddress!, raw.count, nil, COMPRESSION_LZFSE)
            }
        }
        let compressed = written > 0 && written < raw.count
        if compressed { packed.count = written }
        let record = Record(storageVersion: 1, version: audio.version, createdAt: audio.createdAt,
            marks: audio.marks, sampleRate: audio.sampleRate, byteCount: raw.count,
            compressed: compressed, checksum: Data(SHA256.hash(data: raw)), payload: compressed ? packed : raw)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(record)
    }
    static func decode(_ bytes: Data) throws -> ReaderCachedSpeech {
        let decoder = PropertyListDecoder()
        guard let record = try? decoder.decode(Record.self, from: bytes) else {
            return try decoder.decode(ReaderCachedSpeech.self, from: bytes)
        }
        guard record.storageVersion == 1, record.byteCount > 0,
              record.byteCount <= maximumPCMBytes, record.byteCount.isMultiple(of: 2),
              ReaderSpeechAudioFormat.isSupported(record.sampleRate), !record.payload.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var pcm: Data
        if record.compressed {
            // One extra byte detects a payload larger than its declared size.
            pcm = Data(count: record.byteCount + 1)
            let decoded = pcm.withUnsafeMutableBytes { destination in
                record.payload.withUnsafeBytes { source in
                    compression_decode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, record.byteCount + 1,
                        source.bindMemory(to: UInt8.self).baseAddress!, record.payload.count, nil, COMPRESSION_LZFSE)
                }
            }
            guard decoded == record.byteCount else { throw CocoaError(.fileReadCorruptFile) }
            pcm.count = decoded
        } else { pcm = record.payload }
        guard pcm.count == record.byteCount, Data(SHA256.hash(data: pcm)) == record.checksum else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return ReaderCachedSpeech(version: record.version, createdAt: record.createdAt,
            marks: record.marks, pcm: pcm, sampleRate: record.sampleRate)
    }
}

/// The facade owns small in-memory state only. Reads and writes never block its
/// executor, so publishing a completed synthesis cannot wait for disk work.
actor ReaderSpeechDiskCache {
    static let shared = ReaderSpeechDiskCache()
    static let bookLimit = 64 * 1024 * 1024
    static let previewLimit = 8 * 1024 * 1024
    static let pendingLimit = 16 * 1024 * 1024
    private final class Entry: NSObject {
        let value: ReaderCachedSpeech
        init(_ value: ReaderCachedSpeech) { self.value = value }
    }
    private final class Memory: @unchecked Sendable {
        let entries = NSCache<NSString, Entry>()
        private let lock = NSLock()
        private var epoch: UInt64 = 0
        init() { entries.totalCostLimit = 24 * 1024 * 1024 }
        var generation: UInt64 { lock.lock(); defer { lock.unlock() }; return epoch }
        func invalidate() { lock.lock(); epoch &+= 1; entries.removeAllObjects(); lock.unlock() }
    }
    private struct Pending {
        let audio: ReaderCachedSpeech
        let generation: UInt64
    }
    private nonisolated let memory = Memory()
    private let folder: URL
    private let previewFolder: URL
    private let files: ReaderSpeechCacheFiles
    private var pending: [String: Pending] = [:]
    private var order: [String] = []
    private var pendingBytes = 0
    private var writing = false
    private var flushWaiters: [CheckedContinuation<Void, Never>] = []
    private var onDiskRead: (@Sendable () -> Void)?
    var generation: UInt64 { memory.generation }
    var queuedPersistenceBytes: Int { pendingBytes }
    func setDiskReadObserver(_ observer: (@Sendable () -> Void)?) { onDiskRead = observer }
    func setDiskWriteObserver(_ observer: (@Sendable () -> Void)?) async { await files.setObserver(observer) }

    init(root: URL? = nil, bookLimit: Int = ReaderSpeechDiskCache.bookLimit,
         previewLimit: Int = ReaderSpeechDiskCache.previewLimit) {
        let cacheRoot = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let support = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        folder = cacheRoot.appendingPathComponent("ReaderSpeechV4_PCM", isDirectory: true)
        previewFolder = cacheRoot.appendingPathComponent("ReaderVoicePreviewsV4_PCM", isDirectory: true)
        files = ReaderSpeechCacheFiles(cacheRoot: cacheRoot, support: support,
            bookLimit: bookLimit, previewLimit: previewLimit)
    }
    nonisolated func key(text: String, voiceID: String, rate: Float, accountKey: String,
                         kind: String = "book", sampleRate: Int = ReaderSpeechAudioFormat.sampleRate,
                         region: String = ReaderAzureConfiguration.region) -> String {
        precondition(ReaderSpeechAudioFormat.isSupported(sampleRate))
        let rateValue = Int((Double(rate) * 100).rounded())
        let source = "ReaderPCM-v5-\(sampleRate)|\(region.lowercased())|\(kind)|\(voiceID)|\(rateValue)|\(accountKey)|\(text)"
        let prefix = kind == "preview" ? "preview_" : "book_"
        return prefix + SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func url(_ key: String) -> URL {
        (key.hasPrefix("preview_") ? previewFolder : folder).appendingPathComponent(key + ".cache")
    }
    nonisolated func memoryValue(for key: String) -> ReaderCachedSpeech? {
        guard let entry = memory.entries.object(forKey: key as NSString)?.value,
              Date().timeIntervalSince(entry.createdAt) < (key.hasPrefix("preview_") ? 30 : 3) * 86400
        else { return nil }
        return entry
    }
    func load(_ key: String) async -> ReaderCachedSpeech? {
        if let entry = memoryValue(for: key) { return entry }
        let epoch = generation
        let path = url(key)
        let observer = onDiskRead
        let maxAge: TimeInterval = (key.hasPrefix("preview_") ? 30 : 3) * 86400
        // Independent read executor: a blocked writer cannot delay the next
        // lane's cache miss or an unrelated cached passage.
        let entry = await Task.detached(priority: .userInitiated) { () -> ReaderCachedSpeech? in
            observer?()
            guard let meta = try? FileManager.default.attributesOfItem(atPath: path.path),
                  let modified = meta[.modificationDate] as? Date,
                  Date().timeIntervalSince(modified) < maxAge,
                  let size = meta[.size] as? NSNumber, size.intValue <= 64 * 1024 * 1024,
                  let bytes = try? Data(contentsOf: path, options: .mappedIfSafe),
                  let audio = try? ReaderSpeechStorage.decode(bytes),
                  audio.version == ReaderSpeechAudioFormat.cacheVersion,
                  ReaderSpeechAudioFormat.isSupported(audio.sampleRate),
                  !audio.pcm.isEmpty, audio.pcm.count.isMultiple(of: 2),
                  audio.pcm.count <= ReaderSpeechStorage.maximumPCMBytes else { return nil }
            return audio
        }.value
        guard generation == epoch, !Task.isCancelled, let entry else { return nil }
        remember(entry, key: key)
        return entry
    }
    private func valid(_ entry: ReaderCachedSpeech) -> Bool {
        entry.version == ReaderSpeechAudioFormat.cacheVersion && ReaderSpeechAudioFormat.isSupported(entry.sampleRate)
            && !entry.pcm.isEmpty && entry.pcm.count.isMultiple(of: 2)
            && entry.pcm.count <= ReaderSpeechStorage.maximumPCMBytes
    }
    private func remember(_ entry: ReaderCachedSpeech, key: String) {
        memory.entries.setObject(Entry(entry), forKey: key as NSString, cost: entry.pcm.count + entry.marks.count * 16)
    }
    /// Explicit awaited persistence for callers that need a durable result.
    func store(_ entry: ReaderCachedSpeech, key: String, generation expected: UInt64? = nil) async {
        let epoch = expected ?? generation
        guard epoch == generation, valid(entry) else { return }
        remember(entry, key: key)
        let memory = self.memory
        await files.store(entry, key: key, isCurrent: { memory.generation == epoch })
    }
    /// Synthesis uses this bounded, nonblocking handoff. Memory is visible
    /// before the lane is released; persistence pressure drops old disk work,
    /// never audio or a foreground consumer.
    func enqueueStore(_ entry: ReaderCachedSpeech, key: String, generation expected: UInt64?) {
        let epoch = expected ?? generation
        guard epoch == generation, valid(entry) else { return }
        remember(entry, key: key)
        guard entry.pcm.count <= Self.pendingLimit else { return }
        if let replaced = pending.removeValue(forKey: key) { pendingBytes -= replaced.audio.pcm.count }
        order.removeAll { $0 == key }
        while pendingBytes + entry.pcm.count > Self.pendingLimit, !order.isEmpty {
            if let removed = pending.removeValue(forKey: order.removeFirst()) { pendingBytes -= removed.audio.pcm.count }
        }
        pending[key] = Pending(audio: entry, generation: epoch)
        order.append(key)
        pendingBytes += entry.pcm.count
        guard !writing else { return }
        writing = true
        Task(priority: .utility) { await drainWrites() }
    }
    private func drainWrites() async {
        while !order.isEmpty {
            let key = order.removeFirst()
            guard let item = pending.removeValue(forKey: key) else { continue }
            pendingBytes -= item.audio.pcm.count
            let memory = self.memory
            await files.store(item.audio, key: key, isCurrent: { memory.generation == item.generation })
        }
        writing = false
        let waiters = flushWaiters
        flushWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
    func flushPendingWrites() async {
        guard writing else { return }
        await withCheckedContinuation { flushWaiters.append($0) }
    }
    func evictMemory() { memory.entries.removeAllObjects() }
    func clear() async {
        memory.invalidate()
        pending.removeAll(); order.removeAll(); pendingBytes = 0
        await files.clear()
    }
    func maintain() async { await files.maintain() }
    func diskBytes() async -> Int { await files.diskBytes() }
    func countPreviews(voiceIDs: [String], key: String) async -> Int {
        var count = 0
        for id in voiceIDs {
            if await load(self.key(text: ReaderVoicePreviewText.forVoice(id), voiceID: id,
                                   rate: 1, accountKey: key, kind: "preview")) != nil { count += 1 }
        }
        return count
    }
}

/// A single utility worker owns disk mutation and compression, never synthesis.
private actor ReaderSpeechCacheFiles {
    private let cacheRoot: URL
    private let support: URL
    private let folder: URL
    private let previewFolder: URL
    private let bookLimit: Int
    private let previewLimit: Int
    private var prepared = false
    private var observer: (@Sendable () -> Void)?
    init(cacheRoot: URL, support: URL, bookLimit: Int, previewLimit: Int) {
        self.cacheRoot = cacheRoot; self.support = support
        self.bookLimit = max(0, bookLimit); self.previewLimit = max(0, previewLimit)
        folder = cacheRoot.appendingPathComponent("ReaderSpeechV4_PCM", isDirectory: true)
        previewFolder = cacheRoot.appendingPathComponent("ReaderVoicePreviewsV4_PCM", isDirectory: true)
    }
    func setObserver(_ observer: (@Sendable () -> Void)?) { self.observer = observer }
    func maintain() {
        let fm = FileManager.default
        for name in ["ReaderSpeechV2", "ReaderSpeechV3_48k"] {
            try? fm.removeItem(at: cacheRoot.appendingPathComponent(name, isDirectory: true))
        }
        for name in ["ReaderVoicePreviewsV2", "ReaderVoicePreviewsV3_48k"] {
            try? fm.removeItem(at: support.appendingPathComponent(name, isDirectory: true))
        }
        for directory in [folder, previewFolder] {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            var directory = directory
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        // Preserve current downloaded previews, but move them out of user data.
        let old = support.appendingPathComponent("ReaderVoicePreviewsV4_PCM", isDirectory: true)
        if old.standardizedFileURL != previewFolder.standardizedFileURL,
           let files = try? fm.contentsOfDirectory(at: old, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "cache" {
                let target = previewFolder.appendingPathComponent(file.lastPathComponent)
                if !fm.fileExists(atPath: target.path) { try? fm.moveItem(at: file, to: target) }
                else { try? fm.removeItem(at: file) }
            }
            // Only remove the directory when all moves succeeded.
            if (try? fm.contentsOfDirectory(atPath: old.path).isEmpty) == true { try? fm.removeItem(at: old) }
        }
        trim(folder, limit: bookLimit, maxAge: 3 * 86400)
        trim(previewFolder, limit: previewLimit, maxAge: 30 * 86400)
        prepared = true
    }
    func store(_ entry: ReaderCachedSpeech, key: String, isCurrent: @Sendable () -> Bool) {
        guard isCurrent() else { return }
        observer?()
        guard isCurrent(), let encoded = try? ReaderSpeechStorage.encode(entry), isCurrent() else { return }
        if !prepared { maintain() }
        let preview = key.hasPrefix("preview_")
        let directory = preview ? previewFolder : folder
        let limit = preview ? previewLimit : bookLimit
        guard encoded.count <= limit else { return }
        let path = directory.appendingPathComponent(key + ".cache")
        // Enforce the budget on every write, including all voice/rate/account
        // variants. Reserve the new entry's space before its atomic replacement.
        guard trim(directory, limit: limit - encoded.count, maxAge: (preview ? 30 : 3) * 86400, excluding: path) <= limit - encoded.count else { return }
        guard isCurrent() else { return }
        do { try encoded.write(to: path, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        catch {
            #if DEBUG
            NSLog("[ReaderAudio] cache write failed: %@", error.localizedDescription)
            #endif
        }
    }
    func clear() {
        maintain()
        for directory in [folder, previewFolder] {
            for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
                where file.pathExtension == "cache" { try? FileManager.default.removeItem(at: file) }
        }
    }
    func diskBytes() -> Int {
        [folder, previewFolder].reduce(0) { total, directory in
            total + ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
                .filter { $0.pathExtension == "cache" }
                .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
    }
    @discardableResult
    private func trim(_ directory: URL, limit: Int, maxAge: TimeInterval, excluding: URL? = nil) -> Int {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        var records: [(URL, Date, Int)] = []
        var total = 0
        for file in files where file.pathExtension == "cache" && file != excluding {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
            let date = values.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(date) > maxAge {
                do { try fm.removeItem(at: file); continue } catch { }
            }
            let size = values.fileSize ?? 0
            total += size; records.append((file, date, size))
        }
        for record in records.sorted(by: { $0.1 < $1.1 }) where total > limit {
            do { try fm.removeItem(at: record.0); total -= record.2 } catch { }
        }
        return total
    }
}

enum ReaderVoicePreviewText {
    static func forVoice(_ id: String) -> String {
        "你好，我是\(MicrosoftVoices.name(for: id))。现在由我为阁下朗读。"
    }
}

/// One PCM synthesis. Does not play through the Speech SDK speaker.
/// Disk caching/prefetch and previews share this exact format and SSML encoding.
enum ReaderSpeechOfflineSynthesizer {
    static func ssml(_ text: String, voice: String, rate: Float) -> (body: String, prefix: Int) {
        let xml = SpeechXMLText(text)
        let safeRate = rate.isFinite ? min(3, max(0.5, rate)) : 1
        let ratePercent = Int(((Double(safeRate) - 1) * 100).rounded())
        let sign = ratePercent >= 0 ? "+" : ""
        // Escaping keeps this pure builder safe; synthesis rejects unknown IDs.
        let safeVoice = SpeechXMLText(voice).escaped
        let start = "<speak version=\"1.0\" xmlns=\"http://www.w3.org/2001/10/synthesis\" xml:lang=\"zh-CN\"><voice name=\"\(safeVoice)\"><prosody rate=\"\(sign)\(ratePercent)%\">"
        return (start + xml.escaped + "</prosody></voice></speak>", (start as NSString).length)
    }

    static func synthesize(text: String, voice: String, rate: Float,
                           credential: String, sampleRate: Int, region: String = ReaderAzureConfiguration.region,
                           cancellation: ReaderSynthesisCancellation,
                           onAudio: (@Sendable (Data) -> Void)? = nil,
                           onBoundary: (@Sendable (UInt, UInt, String) -> Void)? = nil,
                           onCompleted: (@Sendable () -> Void)? = nil) throws -> ReaderCachedSpeech {
        try cancellation.check()
        guard ReaderSpeechAudioFormat.isSupported(sampleRate) else {
            throw NSError(domain: "ReaderAudioFormat", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "不支持的 Azure PCM 采样率"])
        }
        let spec = ssml(text, voice: voice, rate: rate)
        guard SpeechXMLText.validVoiceID(voice), MicrosoftVoices.all.contains(where: { $0.id == voice }) else {
            throw NSError(domain: "ReaderSpeechVoice", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "所选微软音色 ID 无效。"])
        }
        let capture = ReaderSpeechCapture(sampleRate: sampleRate)
        guard let region = ReaderAzureConfiguration.normalized(region) else {
            throw NSError(domain: "ReaderSpeechRegion", code: 1, userInfo: [NSLocalizedDescriptionKey: "Azure 区域无效"])
        }
        let config = try SPXSpeechConfiguration(subscription: credential, region: region)
        config.speechSynthesisVoiceName = voice
        config.setSpeechSynthesisOutputFormat(sampleRate == 24_000
            ? .raw24Khz16BitMonoPcm : .raw48Khz16BitMonoPcm)
        let output = SPXPushAudioOutputStream(writeHandler: { data -> UInt in
            guard !cancellation.isCancelled else { return 0 }
            capture.append(data)
            onAudio?(data)
            return UInt(data.count)
        }, closeHandler: {})!
        let audio = try SPXAudioConfiguration(streamOutput: output)
        let synth = try SPXSpeechSynthesizer(speechConfiguration: config, audioConfiguration: audio)
        synth.addSynthesisStartedEventHandler { [weak synth] _, _ in
            // Close the small cancel-before-speak race: stopSpeaking issued before
            // the SDK starts must not allow the subsequently started request to run.
            guard cancellation.isCancelled else { return }
            DispatchQueue.global(qos: .userInitiated).async { try? synth?.stopSpeaking() }
        }
        synth.addSynthesisWordBoundaryEventHandler { _, event in
            capture.mark(raw: event.textOffset, ticks: event.audioOffset, text: event.text)
            onBoundary?(event.textOffset, event.audioOffset, event.text)
        }
        cancellation.register { [weak synth] in try? synth?.stopSpeaking() }
        try cancellation.check()
        let result = try synth.speakSsml(spec.body)
        try cancellation.check()
        guard result.reason == SPXResultReason.synthesizingAudioCompleted,
              let entry = capture.finish(text: text, ssmlPrefix: spec.prefix) else {
            throw NSError(domain: "ReaderSpeechSynthesis", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Azure 未返回完整音频。请检查网络及服务配额。"])
        }
        // End-of-stream belongs to the SDK's audio-production boundary, NOT
        // the later full-PCM disk-encoding boundary. Without this signal, the
        // player can underrun waiting for a large .cache file to be written.
        onCompleted?()
        return entry
    }
}

/// All synthesis consumers use the same keyed scheduler, including streaming playback.
enum ReaderSpeechSynthesis {
    static func request(text: String, voice: String, rate: Float, credential: String,
                        sampleRate: Int = ReaderSpeechAudioFormat.sampleRate,
                        region: String = ReaderAzureConfiguration.region,
                        kind: String = "book", priority: ReaderSpeechSynthesisScheduler.Priority,
                        onAudio: (@Sendable (Data) -> Void)? = nil,
                        onBoundary: (@Sendable (UInt, UInt, String) -> Void)? = nil,
                        onCompleted: (@Sendable () -> Void)? = nil) async throws -> ReaderSpeechSynthesisScheduler.Delivery {
        try Task.checkCancellation()
        let cache = ReaderSpeechDiskCache.shared
        let key = cache.key(text: text, voiceID: voice, rate: rate, accountKey: credential,
                            kind: kind, sampleRate: sampleRate, region: region)
        if let hit = cache.memoryValue(for: key) {
            return .init(audio: hit, isProducer: false)
        }
        return try await ReaderSpeechSynthesisScheduler.shared.request(key: key, priority: priority,
            onAudio: onAudio, onBoundary: onBoundary, onCompleted: onCompleted) { cancellation in
            try ReaderSpeechOfflineSynthesizer.synthesize(text: text, voice: voice, rate: rate,
                credential: credential, sampleRate: sampleRate, region: region, cancellation: cancellation, onAudio: { cancellation.stream.audio($0) },
                onBoundary: { cancellation.stream.boundary($0, $1, $2) },
                onCompleted: { cancellation.stream.completed() })
        }
    }
}

/// A consumer scope only; concurrency, duplicate keys and SDK cancellation belong
/// to the shared scheduler. Cancelling this scope leaves other subscribers intact.
/// Deduplicated look-ahead requests. Each request owns its completion and
/// deadline; success, failure, timeout and cancellation all notify exactly once.
/// A late result cannot complete a replacement request for the same cache key.
final class ReaderSpeechPrefetchQueue {
    typealias Completion = (Result<Void, Error>) -> Void
    typealias Operation = (String, String, Float, String, Int, Bool, String) async throws -> Void
    enum Failure: LocalizedError {
        case timedOut
        var errorDescription: String? { "语音预合成超时，请重试。" }
    }
    private final class Work {
        let id = UUID()
        var task: Task<Void, Never>?
        var timeout: DispatchWorkItem?
        var callbacks: [Completion] = []
        var urgent = false
        var run: ((Bool) async throws -> Void)?
    }
    private let lock = NSLock()
    private var work: [String: Work] = [:]
    private var order: [String] = []
    private var activeBackground: String?
    private let timeoutSeconds: TimeInterval
    private let operation: Operation

    init(timeoutSeconds: TimeInterval = 30, operation: Operation? = nil) {
        self.timeoutSeconds = timeoutSeconds
        self.operation = operation ?? { text, voice, rate, credential, sampleRate, urgent, region in
            _ = try await ReaderSpeechSynthesis.request(text: text, voice: voice, rate: rate,
                credential: credential, sampleRate: sampleRate, region: region,
                priority: urgent ? .interactive : .prefetch)
        }
    }
    func cancel() {
        lock.lock()
        let abandoned = Array(work.values)
        work.removeAll(); order.removeAll(); activeBackground = nil
        lock.unlock()
        for item in abandoned {
            item.timeout?.cancel(); item.task?.cancel()
            Self.deliver(item.callbacks, result: .failure(CancellationError()))
        }
    }
    func prepare(text: String, voice: String, rate: Float, credential: String,
                 urgent: Bool = false, onReady: Completion? = nil) {
        let sampleRate = ReaderSpeechAudioFormat.sampleRate
        let region = ReaderAzureConfiguration.region
        let key = ReaderSpeechDiskCache.shared.key(text: text, voiceID: voice,
            rate: rate, accountKey: credential, sampleRate: sampleRate, region: region)
        lock.lock()
        if let existing = work[key] {
            if let onReady { existing.callbacks.append(onReady) }
            if urgent && existing.task == nil {
                order.removeAll { $0 == key }
                existing.urgent = true
                startLocked(key, item: existing)
            }
            lock.unlock()
            return
        }
        let item = Work()
        item.urgent = urgent
        let operation = self.operation
        item.run = { priority in try await operation(text, voice, rate, credential, sampleRate, priority, region) }
        if let onReady { item.callbacks.append(onReady) }
        work[key] = item
        if urgent { startLocked(key, item: item) }
        else { order.append(key); startNextLocked() }
        lock.unlock()
    }
    private func startNextLocked() {
        guard activeBackground == nil else { return }
        while !order.isEmpty {
            let key = order.removeFirst()
            guard let item = work[key] else { continue }
            activeBackground = key
            startLocked(key, item: item)
            break
        }
    }
    private func startLocked(_ key: String, item: Work) {
        let id = item.id
        let run = item.run!
        let urgent = item.urgent
        let timeout = DispatchWorkItem { [weak self] in
            self?.finish(key: key, id: id, result: .failure(Failure.timedOut))
        }
        item.timeout = timeout
        item.task = Task { [weak self] in
            let result: Result<Void, Error>
            do {
                try await run(urgent)
                try Task.checkCancellation()
                result = .success(())
            } catch { result = .failure(error) }
            self?.finish(key: key, id: id, result: result)
        }
        // Waiting behind earlier passages does not consume the synthesis
        // deadline. Only one background Task is admitted, in source order.
        DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)
    }
    private func finish(key: String, id: UUID, result: Result<Void, Error>) {
        lock.lock()
        guard let item = work[key], item.id == id else { lock.unlock(); return }
        work.removeValue(forKey: key)
        if activeBackground == key { activeBackground = nil }
        startNextLocked()
        lock.unlock()
        item.timeout?.cancel(); item.task?.cancel()
        Self.deliver(item.callbacks, result: result)
    }
    private static func deliver(_ callbacks: [Completion], result: Result<Void, Error>) {
        guard !callbacks.isEmpty else { return }
        DispatchQueue.main.async { callbacks.forEach { $0(result) } }
    }
    deinit { cancel() }
}
