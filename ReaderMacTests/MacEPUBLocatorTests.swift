import Foundation
import Testing
@testable import ReaderMac

@Suite("macOS EPUB 定位兼容")
struct MacEPUBLocatorTests {
    @Test func crossPlatformStableLocator() {
        let document = EPUBParser.Document(text: "第一章\n阳光照在窗前。", headings: [], styles: [], pageBreaks: [],
            spineRanges: [.init(href: "OPS/1.xhtml", startUTF16: 0, lengthUTF16: 12)])
        let mapper = ReaderEPUBLocatorMapper(document: document, digest: "same-epub-bytes")
        let saved = mapper.locator(at: 4)
        #expect(mapper.resolve(saved)?.offset == 4)
    }
}
