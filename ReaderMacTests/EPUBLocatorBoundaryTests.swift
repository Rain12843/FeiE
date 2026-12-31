import Foundation
import Testing
@testable import ReaderMac

@Suite("EPUB locator 边界")
struct EPUBLocatorBoundaryTests {
    private func mapper(_ text: String, start: Int = 0, length: Int) -> ReaderEPUBLocatorMapper {
        ReaderEPUBLocatorMapper(document: .init(text: text, headings: [], styles: [], pageBreaks: [],
            spineRanges: [.init(href: "chapter.xhtml", startUTF16: start, lengthUTF16: length)]), digest: "test")
    }
    @Test func overlongChapterHasNoOutOfBoundsSuffix() {
        let m = mapper("第一章\n阳光照在窗前。", length: 12)
        let loc = m.locator(at: 4)
        #expect(loc.quote == "阳光照在窗前。")
        #expect(loc.suffix.isEmpty)
        #expect(m.resolve(loc)?.offset == 4)
        #expect(m.resolve(loc)?.exact == true)
    }
    @Test func quoteDoesNotCrossChapter() {
        let m = ReaderEPUBLocatorMapper(document: .init(text: "甲章正文乙章正文", headings: [], styles: [], pageBreaks: [],
            spineRanges: [.init(href: "a", startUTF16: 0, lengthUTF16: 4), .init(href: "b", startUTF16: 4, lengthUTF16: 4)]), digest: "test")
        let loc = m.locator(at: 2)
        #expect(loc.quote == "正文")
        #expect(loc.suffix.isEmpty)
        #expect(m.resolve(loc)?.offset == 2)
        #expect(m.resolve(loc)?.exact == true)
    }
    @Test func emptyAndMalformedRangesRemainBounded() {
        #expect(mapper("", length: Int.max).resolve(mapper("", length: Int.max).locator(at: Int.max)) == nil)
        for start in [Int.min, 0, 50, Int.max] {
            for length in [Int.min, 0, 50, Int.max] {
                let m = mapper("🎉正文", start: start, length: length)
                var loc = m.locator(at: Int.max)
                #expect((0..<4).contains(loc.flatUTF16))
                loc.chapterProgress = .nan
                loc.localUTF16 = Int.max
                if let resolved = m.resolve(loc) { #expect((0..<4).contains(resolved.offset)) }
            }
        }
    }
}
