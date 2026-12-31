import XCTest
import AppKit
@testable import ReaderMac

@MainActor final class MacChineseLocalizationTests: XCTestCase {
    func testBundleDeclaresSimplifiedChinese() {
        XCTAssertEqual(Bundle.main.developmentLocalization, "zh-Hans")
        XCTAssertEqual(Bundle.main.preferredLocalizations.first, "zh-Hans")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, "FeiE")
    }
    func testWebSelectionLabelsPreserveQuotedOriginalText() {
        XCTAssertEqual(MacSimplifiedChineseMenus.translatedTitle("Look Up “不愿意退”"), "查询 “不愿意退”")
        XCTAssertEqual(MacSimplifiedChineseMenus.translatedTitle("Translate “繁體 English”"), "翻译 “繁體 English”")
        XCTAssertEqual(MacSimplifiedChineseMenus.translatedTitle("Copy Link with Highlight"), "复制带高亮的链接")
        XCTAssertEqual(MacSimplifiedChineseMenus.translatedTitle("Search with Bing"), "使用必应搜索")
        XCTAssertEqual(MacSimplifiedChineseMenus.translatedTitle("The Book Title"), "The Book Title")
    }
    func testDynamicMenusTranslateWithoutChangingBehavior() {
        let menu = NSMenu(title: "test")
        let item = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let target = NSTextView()
        item.target = target
        item.representedObject = "original selection"
        menu.addItem(item)
        // Exercise the app delegate's actual notification observer.
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        XCTAssertEqual(item.title, "复制")
        XCTAssertEqual(item.action, #selector(NSText.copy(_:)))
        XCTAssertTrue(item.target === target)
        XCTAssertEqual(item.keyEquivalent, "c")
        XCTAssertEqual(item.representedObject as? String, "original selection")
        item.title = "Paste"
        NotificationCenter.default.post(name: NSMenu.didChangeItemNotification, object: menu)
        XCTAssertEqual(item.title, "粘贴")
        let speech = NSMenuItem(title: "Speech", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Speech")
        submenu.addItem(withTitle: "Start Speaking", action: nil, keyEquivalent: "")
        speech.submenu = submenu
        menu.addItem(speech)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        XCTAssertEqual(speech.title, "朗读")
        XCTAssertEqual(submenu.items.first?.title, "开始朗读")
    }
}
