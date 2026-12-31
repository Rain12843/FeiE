import Foundation
import Testing
@testable import Reader

@Suite("EPUB 跨版式定位")
struct ReaderEPUBLocatorTests {
    private func sample() -> EPUBParser.Document {
        EPUBParser.Document(
            text: "序章\n从前有座山，山里有座庙。\n第一章\n山下的风吹过村庄。",
            headings: [], styles: [], pageBreaks: [19],
            spineRanges: [
                .init(href: "OEBPS/front.xhtml", startUTF16: 0, lengthUTF16: 19),
                .init(href: "OEBPS/chapter1.xhtml", startUTF16: 20, lengthUTF16: 13)
            ])
    }

    @Test func spineAndQuoteRoundTrip() {
        let document = sample()
        let mapper = ReaderEPUBLocatorMapper(document: document, digest: "test-hash")
        let loc = mapper.locator(at: 5)
        #expect(loc.spineHref == "OEBPS/front.xhtml")
        let mapped = mapper.resolve(loc)
        #expect(mapped?.offset == 5)
        #expect(mapped?.exact == true)
    }

    @Test func wrongBookIsRejected() {
        let mapper = ReaderEPUBLocatorMapper(document: sample(), digest: "one")
        var loc = mapper.locator(at: 0)
        loc.bookDigest = "other"
        #expect(mapper.resolve(loc) == nil)
    }

    @Test func quoteMismatchFallsBackToChapter() {
        let mapper = ReaderEPUBLocatorMapper(document: sample(), digest: "one")
        var loc = mapper.locator(at: 2)
        loc.quote = "不可能存在于此章中的字串"
        let found = mapper.resolve(loc)
        #expect(found?.exact == false)
        #expect(found != nil)
    }

    @Test func priorCacheDecodeHasEmptyRanges() throws {
        let old = #"{"text":"abc","headings":[],"styles":[],"pageBreaks":[]}"#
        let parsed = try JSONDecoder().decode(EPUBParser.Document.self, from: Data(old.utf8))
        #expect(parsed.spineRanges.isEmpty)
    }
}
