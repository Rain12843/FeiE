import XCTest
import CoreFoundation
@testable import Reader

final class ReaderTextEncodingTests: XCTestCase {
    func testUTF16UsesReaderDecoder() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = "作者：测试作者\n第一章\n这是一本中文小说。"
        try text.data(using: .utf16)!.write(to: url)
        XCTAssertEqual(try TextEncodingDetector.read(url), text)
    }

    func testMetadataAndReaderUseSameEncoding() throws {
        let text = "作者：李白\n第一章：中文。"
        let encodings: [String.Encoding] = [.utf8, .utf16LittleEndian, .utf16BigEndian,
            .init(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))),
            .init(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))]
        for encoding in encodings {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
            defer { try? FileManager.default.removeItem(at: url) }
            var data = try XCTUnwrap(text.data(using: encoding))
            if encoding == .utf16LittleEndian { data = Data([0xFF, 0xFE]) + data }
            if encoding == .utf16BigEndian { data = Data([0xFE, 0xFF]) + data }
            try data.write(to: url)
            XCTAssertEqual(try TextEncodingDetector.read(url), text)
            XCTAssertEqual(BookMetadataExtractor.read(url: url, type: "txt").author, "李白")
        }
    }

    func testPrefixDoesNotMisclassifyTruncatedUTF8() throws {
        let text = "作者：张三\n" + String(repeating: "中文", count: 5000)
        let prefix = Data(text.utf8.prefix(8192))
        XCTAssertTrue(try TextEncodingDetector.decodePrefix(prefix).text.hasPrefix("作者：张三"))
        XCTAssertEqual(try TextEncodingDetector.decodePrefix(prefix).encodingName, "UTF-8")
    }

    func testMalformedBOMIsRejected() {
        XCTAssertThrowsError(try TextEncodingDetector.decode(Data([0xFF, 0xFE, 0x41])))
        XCTAssertThrowsError(try TextEncodingDetector.decode(Data([0xEF, 0xBB, 0xBF, 0xFF])))
    }
}
