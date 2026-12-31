import XCTest

/// 可选的真机/模拟器端到端测试：只有存在隔离的 EPUB 回归样本时运行。
final class ReaderCoreTextInteractionTests: XCTestCase {
    @MainActor
    func testEPUBUsesNativeReaderInsteadOfWebPage() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let book = app.buttons["EPUB 交互回归样本"]
        guard book.waitForExistence(timeout: 12) else {
            throw XCTSkip("书库中未安装 EPUB 交互回归样本")
        }
        book.tap()
        XCTAssertFalse(app.webViews.firstMatch.exists, "EPUB 不应由 WebKit 阅读视图呈现")
        // CoreText UIView 在 iOS 无固定辅助功能角色，验证阅读功能入口可交互。
        let menu = app.buttons["阅读功能"]
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
    }
}
