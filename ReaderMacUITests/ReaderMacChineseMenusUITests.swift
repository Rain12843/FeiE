import XCTest

final class ReaderMacChineseMenusUITests: XCTestCase {
    @MainActor func testSystemMenuBarUsesSimplifiedChineseEvenWithEnglishPreference() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        for title in ["文件", "编辑", "显示", "窗口", "帮助"] {
            XCTAssertTrue(app.menuBarItems[title].waitForExistence(timeout: 5), "Missing Chinese menu: \(title)")
        }
        for title in ["File", "Edit", "View", "Window", "Help"] {
            XCTAssertFalse(app.menuBarItems[title].exists)
        }
        app.menuBarItems["编辑"].click()
        // AppKit may apply its standard Simplified Chinese wording after menu validation.
        let copyItem = app.menuItems.matching(NSPredicate(format: "title IN %@", ["复制", "拷贝"])).firstMatch
        XCTAssertTrue(copyItem.waitForExistence(timeout: 3))
        XCTAssertFalse(app.menuItems["Copy"].exists)
        XCTAssertTrue(app.menuItems["粘贴"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "简体中文编辑菜单"; screenshot.lifetime = .keepAlways
        add(screenshot)
        app.typeKey(.escape, modifierFlags: [])
        app.terminate()
    }
}
