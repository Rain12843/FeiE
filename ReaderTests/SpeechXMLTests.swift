import XCTest
import Foundation
@testable import Reader

final class SpeechXMLTests: XCTestCase {
    func testIllegalXMLCharactersAreRemovedBeforeSynthesis() {
        let xml = ReaderSpeechOfflineSynthesizer.ssml( "甲\u{0}乙\u{B}丙\u{FFFE}🙂&<", voice: "zh-CN-XiaoxiaoNeural", rate: 1).body
        XCTAssertTrue(XMLParser(data: Data(xml.utf8)).parse())
        XCTAssertFalse(xml.contains("\u{0}"))
    }
    func testSanitizingPreservesUTF16AndEntityOffsets() {
        let source = "甲\u{0}&<🙂\r\n乙\u{FFFF}"
        let xml = SpeechXMLText(source)
        XCTAssertEqual(xml.plain, "甲 &<🙂\n\n乙 ")
        XCTAssertEqual(xml.plain.utf16.count, source.utf16.count)
        let index = (xml.escaped as NSString).range(of: "乙").location
        XCTAssertEqual(xml.sourceOffset(encoded: index), (source as NSString).range(of: "乙").location)
        XCTAssertNil(xml.sourceOffset(encoded: Int.max))
        XCTAssertFalse(SpeechXMLText.validVoiceID("zh-CN-\"><audio>"))
        XCTAssertTrue(SpeechXMLText.validVoiceID("zh-CN-XiaoxiaoNeural"))
    }
    func testVoiceAttributeCannotInjectXMLAndNonfiniteRateDoesNotCrash() {
        let xml = ReaderSpeechOfflineSynthesizer.ssml( "正文", voice: "bad\"><audio src='x'/>\u{0}", rate: .nan).body
        XCTAssertTrue(XMLParser(data: Data(xml.utf8)).parse())
        XCTAssertFalse(xml.contains("<audio"))
    }
    func testBoundaryMappingAfterEntitiesControlsAndEmoji() {
        let text = "&&&&&&&&&&&&&&&&🙂甲\u{0}乙乙"
        let spec = ReaderSpeechOfflineSynthesizer.ssml(text, voice: "zh-CN-XiaoxiaoNeural", rate: 1)
        let encoded = SpeechXMLText(text).escaped as NSString
        var mapper = ReaderSpeechMarkMapper(text: text, prefixLength: spec.prefix)
        // Advance through punctuation so the bounded mapper sees the actual position.
        for i in 0..<16 {
            XCTAssertEqual(mapper.accept(raw: spec.prefix + i * 5, ticks: UInt(i * 100_000), spoken: "&")?.position, i)
        }
        let offset = encoded.range(of: "🙂").location
        XCTAssertEqual(mapper.accept(raw: spec.prefix + offset, ticks: 2_000_000, spoken: "🙂")?.position, 16)
        let first = encoded.range(of: "乙").location
        XCTAssertEqual(mapper.accept(raw: spec.prefix + first, ticks: 3_000_000, spoken: "乙")?.position, 20)
        XCTAssertEqual(mapper.accept(raw: spec.prefix + first + 1, ticks: 4_000_000, spoken: "乙")?.position, 21)
        XCTAssertNil(mapper.accept(raw: Int.min, ticks: 5_000_000, spoken: "不存在"))
    }
    func testExactEntityOffsetsAndNoDistantRepeatJump() {
        let source = "&&&&&&&&&&&&&&&&🙂甲\u{0}乙乙"
        let xml = SpeechXMLText(source)
        var mapper = SpeechXMLBoundaryMapper(text: source, prefixLength: 100)
        for i in 0..<16 {
            XCTAssertEqual(mapper.accept(raw: 100 + i * 5, time: Double(i) / 100, spoken: "&")?.location, i)
        }
        let offset = (xml.escaped as NSString).range(of: "乙").location
        XCTAssertEqual(mapper.accept(raw: 100 + offset, time: 0.3, spoken: "乙")?.location, 20)
        XCTAssertEqual(mapper.accept(raw: 100 + offset + 1, time: 0.4, spoken: "乙")?.location, 21)
        XCTAssertNil(mapper.accept(raw: Int.max, time: 0.5, spoken: "不存在"))
        XCTAssertNil(mapper.accept(raw: Int.min, time: 0.5, spoken: "不存在"))
    }
    func testInvalidVoiceFailsBeforeSDKConfiguration() {
        XCTAssertThrowsError(try ReaderSpeechOfflineSynthesizer.synthesize(
            text: "甲\u{0}乙", voice: "bad\"><voice>", rate: 1,
            credential: "unused", sampleRate: 24_000, cancellation: ReaderSynthesisCancellation())) { error in
                XCTAssertEqual((error as NSError).domain, "ReaderSpeechVoice")
        }
    }
}
