import XCTest
@testable import ReaderMac

final class MacSharedEncodingTests: XCTestCase {
    func testMalformedBOMDoesNotFallBackToLegacyEncoding() {
        XCTAssertThrowsError(try TextEncodingDetector.decode(Data([0xFF, 0xFE, 0x41])))
        XCTAssertThrowsError(try TextEncodingDetector.decode(Data([0xEF, 0xBB, 0xBF, 0xFF])))
    }
    func testTruncatedPrefixAndCompleteUTF16() throws {
        let prefix = Data(("作者：张三" + String(repeating: "中文", count: 5000)).utf8.prefix(8192))
        let decoded = try TextEncodingDetector.decodePrefix(prefix)
        XCTAssertEqual(decoded.encodingName, "UTF-8")
        XCTAssertTrue(decoded.text.hasPrefix("作者：张三"))
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
            let bom: [UInt8] = encoding == .utf16LittleEndian ? [0xFF, 0xFE] : [0xFE, 0xFF]
            let data = Data(bom) + ("中文😀".data(using: encoding)!)
            XCTAssertEqual(try TextEncodingDetector.decode(data).text, "中文😀")
        }
    }
}
