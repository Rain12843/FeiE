import Foundation
import CoreFoundation

/// TXT 编码检测：BOM 优先，UTF-8 严格解析，最后回退常见简繁中文编码。
/// 无 BOM 的 UTF-16 只在有明显 NUL 交错模式时尝试，避免误判 GBK。
enum TextEncodingDetector {
    enum DetectionError: LocalizedError {
        case unsupportedEncoding
        var errorDescription: String? {
            "无法识别 TXT 文本编码。支持 UTF-8、UTF-16、GB18030、GB2312、Big5；请将文件转换为 UTF-8 后再导入。"
        }
    }
    struct Decoded {
        let text: String
        let encodingName: String
    }

    static func read(_ url: URL) throws -> String {
        try decode(Data(contentsOf: url, options: .mappedIfSafe)).text
    }

    /// Prefix callers may cut through a multibyte character. Prefer a valid
    /// UTF-8 prefix before legacy detection, avoiding false GBK classification.
    static func decodePrefix(_ data: Data) throws -> Decoded {
        if !data.starts(with: [0xFF, 0xFE]) && !data.starts(with: [0xFE, 0xFF]),
           !data.contains(0) {
            for trim in 0...min(3, max(0, data.count - 1)) {
                let candidate = Data(data.dropLast(trim))
                if String(data: candidate, encoding: .utf8) != nil { return try decode(candidate) }
            }
        }
        for trim in 0...min(3, max(0, data.count - 1)) {
            if let decoded = try? decode(Data(data.dropLast(trim))) { return decoded }
        }
        throw DetectionError.unsupportedEncoding
    }

    static func decode(_ data: Data) throws -> Decoded {
        if data.isEmpty { return Decoded(text: "", encodingName: "UTF-8") }
        let bytes = [UInt8](data.prefix(4))
        let formats: [([UInt8], String.Encoding, String)] = [
            ([0xEF, 0xBB, 0xBF], .utf8, "UTF-8 BOM"),
            ([0xFF, 0xFE], .utf16LittleEndian, "UTF-16 LE"),
            ([0xFE, 0xFF], .utf16BigEndian, "UTF-16 BE")
        ]
        for (bom, encoding, name) in formats where bytes.starts(with: bom) {
            if bom.count == 2 && !(data.count - bom.count).isMultiple(of: 2) {
                throw DetectionError.unsupportedEncoding
            }
            guard let text = String(data: data.dropFirst(bom.count), encoding: encoding),
                  !text.contains("\u{FFFD}") else { throw DetectionError.unsupportedEncoding }
            return Decoded(text: text, encodingName: name)
        }
        let sample = Array(data.prefix(512))
        if sample.count >= 8 {
            let evens = stride(from: 0, to: sample.count, by: 2).filter { sample[$0] == 0 }.count
            let odds = stride(from: 1, to: sample.count, by: 2).filter { sample[$0] == 0 }.count
            let pairs = sample.count / 2
            if odds > pairs / 3 && evens <= max(1, pairs / 10),
               let text = String(data: data, encoding: .utf16LittleEndian) {
                return Decoded(text: text, encodingName: "UTF-16 LE")
            }
            if evens > pairs / 3 && odds <= max(1, pairs / 10),
               let text = String(data: data, encoding: .utf16BigEndian) {
                return Decoded(text: text, encodingName: "UTF-16 BE")
            }
        }
        // 无 BOM UTF-16 的 NUL 交错模式必须先于 UTF-8 检测，否则 NUL 字节也会被当作合法 UTF-8。
        if let text = String(data: data, encoding: .utf8) {
            return Decoded(text: text, encodingName: "UTF-8")
        }
        let legacy: [(CFStringEncoding, String)] = [
            (CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue), "GB18030 / GBK"),
            (CFStringEncoding(CFStringEncodings.GB_2312_80.rawValue), "GB2312"),
            (CFStringEncoding(CFStringEncodings.big5.rawValue), "Big5")
        ]
        // 先用 64 KiB 样本判断编码，再只对优先候选执行整本解码。
        // 旧实现会把数十 MB TXT 用 GB18030/GB2312/Big5 完整解码三次。
        let legacySample = Data(data.prefix(64 * 1024))
        let ranked = legacy.compactMap { encoding, name -> (String.Encoding, String, Int)? in
            let nsEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
            guard let text = String(data: legacySample, encoding: nsEncoding),
                  !text.contains("\u{FFFD}") else { return nil }
            return (nsEncoding, name, confidence(text))
        }.sorted { $0.2 > $1.2 }
        for (encoding, name, _) in ranked {
            if let text = String(data: data, encoding: encoding), !text.contains("\u{FFFD}") {
                return Decoded(text: text, encodingName: name)
            }
        }
        // 采样末尾可能截断多字节字符；不能因排名阶段错误淘汰真正的编码。
        let attempted = Set(ranked.map { $0.1 })
        for (encoding, name) in legacy where !attempted.contains(name) {
            let nsEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
            if let text = String(data: data, encoding: nsEncoding), !text.contains("\u{FFFD}") {
                return Decoded(text: text, encodingName: name)
            }
        }
        throw DetectionError.unsupportedEncoding
    }

    private static func confidence(_ text: String) -> Int {
        let frequent = Set("的一是在不了有人我他这中大来上个国们到说时人年生方于后自子也地而可你要有会不为书学读文经现道明看日上天知成起开新分心应经点长时可读在里个后来繁體中文閱讀學習國語書說這裡為長愛台灣個是語聽聲音門頁來還會時麼沒")
        var score = 0
        for scalar in text.prefix(512).unicodeScalars {
            let c = scalar.value
            if c >= 0x4E00 && c <= 0x9FFF {
                score += 1
                if frequent.contains(Character(scalar)) { score += 3 }
            } else if (0x3040...0x30FF).contains(c) { score -= 8 }
            else if c < 0x20 && ![9, 10, 13].contains(c) { score -= 12 }
        }
        return score
    }
}
