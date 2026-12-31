import Foundation

/// 全书 UTF-16 坐标：按换行标记的自然段高亮，不改动朗读引擎内部的词时间轴。
/// `NSString.paragraphRange` 保留段落的换行符，避免 String.Index / UTF-16 坐标混淆。
enum ReaderParagraphRange {
    static func at(_ offset: Int, in text: NSString) -> NSRange? {
        guard text.length > 0 else { return nil }
        let safe = min(max(0, offset), text.length - 1)
        var range = text.paragraphRange(for: NSRange(location: safe, length: 0))
        // 朗读光标落在换行上时归入前段；空行不吞并下一自然段。
        if range.length > 0 && safe > 0 {
            let current = text.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            if current.isEmpty {
                range = text.paragraphRange(for: NSRange(location: safe - 1, length: 0))
            }
        }
        // 删除段落尾部的换行符，让黄色高亮只落在可读文字上。
        while range.length > 0 {
            let code = text.character(at: NSMaxRange(range) - 1)
            guard code == 10 || code == 13 || code == 0x2028 || code == 0x2029 else { break }
            range.length -= 1
        }
        return range.length > 0 ? range : nil
    }
}
