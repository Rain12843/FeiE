import Foundation

/// XML 1.0 sanitation preserves every original UTF-16 position. Illegal BMP
/// scalars become spaces rather than being deleted; CR avoids XML normalization.
struct SpeechXMLText {
    let plain: String
    let escaped: String
    private let encodedToSource: [Int]

    init(_ source: String) {
        var plain = "", escaped = "", offsets: [Int] = []
        var position = 0
        for scalar in source.unicodeScalars {
            let value = scalar.value
            let legal = value == 9 || value == 10 || value == 13 ||
                (0x20...0xD7FF).contains(value) || (0xE000...0xFFFD).contains(value) ||
                (0x10000...0x10FFFF).contains(value)
            let text = legal ? (value == 13 ? "\n" : String(scalar)) : " "
            let encoded: String
            switch text {
            case "&": encoded = "&amp;"
            case "<": encoded = "&lt;"
            case ">": encoded = "&gt;"
            case "\"": encoded = "&quot;"
            case "'": encoded = "&apos;"
            default: encoded = text
            }
            plain += text
            escaped += encoded
            if encoded == text {
                offsets.append(contentsOf: (0..<text.utf16.count).map { position + $0 })
            } else {
                offsets.append(contentsOf: repeatElement(position, count: encoded.utf16.count))
            }
            position += String(scalar).utf16.count
        }
        self.plain = plain; self.escaped = escaped; self.encodedToSource = offsets
    }

    func sourceOffset(encoded offset: Int) -> Int? {
        guard encodedToSource.indices.contains(offset) else { return nil }
        return encodedToSource[offset]
    }

    static func validVoiceID(_ voice: String) -> Bool {
        !voice.isEmpty && voice.utf8.count <= 128 && voice.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
        }
    }
}

struct SpeechXMLBoundaryMapper {
    private let text: NSString
    private let prefixLength: Int
    private let xml: SpeechXMLText
    private var last = -1
    private var lastTime = -1.0
    init(text: String, prefixLength: Int) {
        let xml = SpeechXMLText(text)
        self.xml = xml
        self.text = xml.plain as NSString
        self.prefixLength = max(0, prefixLength)
    }
    mutating func accept(raw: Int, time: Double, spoken: String) -> NSRange? {
        let token = spoken as NSString
        guard token.length > 0, token.length <= 64, text.length > 0,
              token.length <= text.length else { return nil }
        guard time.isFinite, time >= 0, time < 900, time >= lastTime else { return nil }
        let low = max(0, last + 1)
        let allowedAdvance = lastTime < 0 ? 16 : 24 + Int((time - lastTime) * 30)
        let high = min(text.length - token.length, low + max(16, allowedAdvance))
        guard low <= high else { return nil }
        func matches(_ index: Int) -> Bool {
            index >= low && index <= high && text.substring(with: NSRange(location: index, length: token.length)) == spoken
        }
        var mapped: Int?
        let relative = raw >= prefixLength ? raw - prefixLength : -1
        let candidates = [xml.sourceOffset(encoded: relative), relative, raw].compactMap { $0 }
        for candidate in candidates where candidate >= 0 && candidate <= text.length {
            if matches(candidate) { mapped = candidate; break }
            for distance in 1...6 {
                if matches(candidate - distance) { mapped = candidate - distance; break }
                if matches(candidate + distance) { mapped = candidate + distance; break }
            }
            if mapped != nil { break }
        }
        if mapped == nil {
            for index in low...min(high, low + 12) where matches(index) {
                mapped = index
                break
            }
        }
        guard let index = mapped else { return nil }
        if last >= 0 && index - last > 24 + Int((time - lastTime) * 30) { return nil }
        last = index
        lastTime = time
        return NSRange(location: index, length: token.length)
    }
}
