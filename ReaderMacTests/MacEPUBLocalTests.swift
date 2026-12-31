import Foundation
import Testing
@testable import ReaderMac

@Suite("EPUB 本地位置和解析预算", .serialized)
struct MacEPUBLocalTests {
    @Test func positionAndBookmarksStayOnDevice() {
        let digest = "reader-mac-test-\(UUID().uuidString)"
        let defaults = UserDefaults.standard
        defer {
            defaults.removeObject(forKey: "ReaderEPUB.locator.v1.\(digest)")
            defaults.removeObject(forKey: "ReaderEPUB.bookmarks.v1.\(digest)")
        }
        let text = "第一章\n从前有一座山。第二章\n山上有座庙。"
        let document = EPUBParser.Document(
            text: text, headings: [], styles: [], pageBreaks: [],
            spineRanges: [.init(href: "OPS/ch1.xhtml", startUTF16: 0, lengthUTF16: (text as NSString).length)])
        let mapper = ReaderEPUBLocatorMapper(document: document, digest: digest)
        let position = mapper.locator(at: 4)
        ReaderEPUBLocationStore.save(position)
        #expect(ReaderEPUBLocationStore.latest(digest: digest) == position)
        #expect(ReaderEPUBLocationStore.latest(digest: "other-book") == nil)
        ReaderEPUBBookmarkStore.toggle(position)
        #expect(ReaderEPUBBookmarkStore.list(digest: digest) == [position])
        ReaderEPUBBookmarkStore.toggle(position)
        #expect(ReaderEPUBBookmarkStore.list(digest: digest).isEmpty)
        // v1 的本地键保持不变，旧版本书签不丢失。
        #expect(defaults.data(forKey: "ReaderEPUB.locator.v1.\(digest)") != nil)
    }

    @Test func longButProgressingParseIsNotLimitedTo30Seconds() throws {
        var limits = EPUBResourceBudget.Limits()
        #expect(limits.timeout > 30)
        limits.timeout = 0.01
        let budget = EPUBResourceBudget(limits: limits)
        Thread.sleep(forTimeInterval: 0.03)
        #expect(throws: EPUBResourceBudget.BudgetError.self) {
            try budget.check()
        }
    }
}
