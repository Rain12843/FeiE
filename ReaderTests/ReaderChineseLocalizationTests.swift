import XCTest
@testable import Reader

final class ReaderChineseLocalizationTests: XCTestCase {
    func testBundleDeclaresSimplifiedChinese() {
        XCTAssertEqual(Bundle.main.developmentLocalization, "zh-Hans")
        XCTAssertEqual(Bundle.main.preferredLocalizations.first, "zh-Hans")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, "FeiE")
    }
}
