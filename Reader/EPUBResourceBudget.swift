import Foundation
import ZIPFoundation

/// EPUB 安全预算。每次解析创建独立实例；不可共享全局计数器。
final class EPUBResourceBudget {
    struct Limits {
        var maximumEntries = 4_096
        var maximumTotalUncompressedBytes: UInt64 = 512 * 1024 * 1024
        var maximumEntryBytes: UInt64 = 24 * 1024 * 1024
        var maximumTextUTF16Units = 64_000_000
        var maximumExpansionRatio: UInt64 = 4_000
        // 完整 EPUB 的 HTML/CSS/资源可能包含数千章节；30 秒会误判正常书籍。
        // 保留上限防止异常任务长期占用设备，但给予大书充分时间。
        var timeout: TimeInterval = 600
    }
    enum BudgetError: LocalizedError {
        case tooManyFiles, totalTooLarge, entryTooLarge, textTooLarge, suspiciousCompression
        case cancelled, timedOut, unsafePath, duplicatePath, corruptEntry
        var errorDescription: String? {
            switch self {
            case .tooManyFiles: return "EPUB 包含过多文件，已停止解析以保护设备"
            case .totalTooLarge: return "EPUB 解压后数据量超过安全限制，请检查书籍文件"
            case .entryTooLarge: return "EPUB 存在超大单文件，已停止解析"
            case .textTooLarge: return "EPUB 正文超过安全字符预算，已停止解析"
            case .suspiciousCompression: return "EPUB 文件压缩比异常，可能是压缩炸弹"
            case .unsafePath: return "EPUB 包含不安全的资源路径或符号链接"
            case .duplicatePath: return "EPUB 包含重复或大小写冲突的资源路径"
            case .corruptEntry: return "EPUB 资源校验失败，文件可能已损坏"
            case .cancelled: return "EPUB 读取已取消"
            case .timedOut: return "EPUB 解析超过 10 分钟仍未完成，已安全停止。请检查是否为超大型或异常 EPUB 文件"
            }
        }
    }
    private let limits: Limits
    private let start = Date()
    private var extractedBytes: UInt64 = 0
    private var textUnits = 0
    private var visited = Set<String>()

    init(limits: Limits = Limits()) { self.limits = limits }

    func check() throws {
        if Task<Never, Never>.isCancelled || Thread.current.isCancelled { throw BudgetError.cancelled }
        if Date().timeIntervalSince(start) > limits.timeout { throw BudgetError.timedOut }
    }

    func preflight(_ archive: Archive) throws {
        var count = 0
        var declaredTotal: UInt64 = 0
        var paths: [String: Entry.EntryType] = [:]
        for entry in archive {
            let path = try Self.validatedEntryPath(entry)
            guard paths.updateValue(entry.type, forKey: path.lowercased()) == nil else {
                throw BudgetError.duplicatePath
            }
            count += 1
            if count > limits.maximumEntries { throw BudgetError.tooManyFiles }
            let size = UInt64(entry.uncompressedSize)
            if entry.type == .file && size > limits.maximumEntryBytes { throw BudgetError.entryTooLarge }
            let (next, overflow) = declaredTotal.addingReportingOverflow(size)
            if overflow || next > limits.maximumTotalUncompressedBytes { throw BudgetError.totalTooLarge }
            declaredTotal = next
            if entry.type == .file && size > 1_048_576 {
                let compressed = UInt64(entry.compressedSize)
                if compressed == 0 || size / max(compressed, 1) > limits.maximumExpansionRatio {
                    throw BudgetError.suspiciousCompression
                }
            }
            if count.isMultiple(of: 64) { try check() }
        }
        for path in paths.keys {
            var parts = path.split(separator: "/")
            while parts.count > 1 {
                parts.removeLast()
                if paths[parts.joined(separator: "/")] == .file { throw BudgetError.duplicatePath }
            }
        }
        try check()
    }

    /// ZIP member names are literal, not URLs. Never normalize an unsafe entry
    /// into a safe-looking path; all consumers must reject the same archive.
    static func validatedEntryPath(_ entry: Entry) throws -> String {
        guard entry.type != .symlink else { throw BudgetError.unsafePath }
        let path = entry.type == .directory && entry.path.hasSuffix("/")
            ? String(entry.path.dropLast()) : entry.path
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.contains("\\"), !path.contains("\u{0}"),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains(":") }) else {
            throw BudgetError.unsafePath
        }
        return path
    }

    /// OPF/nav references may use ../ within the package, query and fragment.
    /// Absolute URLs, schemes, backslashes and escapes above root fail.
    static func resourcePath(_ href: String, relativeTo parent: String = "") -> String? {
        let clean = href.components(separatedBy: "#")[0].components(separatedBy: "?")[0]
        guard let decoded = clean.removingPercentEncoding, !decoded.isEmpty,
              !decoded.hasPrefix("/"), !decoded.contains("\\"),
              !decoded.contains(":"), !decoded.contains("\u{0}") else { return nil }
        var parts = parent.isEmpty ? [] : parent.split(separator: "/").map(String.init)
        for part in decoded.split(separator: "/", omittingEmptySubsequences: false) {
            if part == "." { continue }
            if part == ".." {
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            } else {
                guard !part.isEmpty else { return nil }
                parts.append(String(part))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    func extract(_ entry: Entry, from archive: Archive) throws -> Data {
        try check()
        _ = try Self.validatedEntryPath(entry)
        let declared = UInt64(entry.uncompressedSize)
        guard declared <= limits.maximumEntryBytes else { throw BudgetError.entryTooLarge }
        if !visited.contains(entry.path) {
            let (next, overflow) = extractedBytes.addingReportingOverflow(declared)
            if overflow || next > limits.maximumTotalUncompressedBytes { throw BudgetError.totalTooLarge }
            visited.insert(entry.path)
            extractedBytes = next
        }
        var bytes = Data()
        let checksum = try archive.extract(entry, consumer: { chunk in
            try self.check()
            guard bytes.count <= Int(self.limits.maximumEntryBytes) - chunk.count else {
                throw BudgetError.entryTooLarge
            }
            guard UInt64(bytes.count) + UInt64(chunk.count) <= declared else { throw BudgetError.corruptEntry }
            bytes.append(chunk)
        })
        guard UInt64(bytes.count) == declared, checksum == entry.checksum else { throw BudgetError.corruptEntry }
        return bytes
    }

    func appendText(units: Int) throws {
        try check()
        guard units >= 0, textUnits <= limits.maximumTextUTF16Units - units else {
            throw BudgetError.textTooLarge
        }
        textUnits += units
    }
}
