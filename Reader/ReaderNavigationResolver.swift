import Foundation

/// Pure navigation decisions; views apply the result to their renderer and speech session.
enum ReaderNavigationResolver {
    static func isCompletedPage(index: Int, count: Int, isPaginating: Bool) -> Bool {
        !isPaginating && count > 0 && index == count - 1
    }

    static func pageIndex(at offset: Int, in pages: [ReadingPage]) -> Int {
        var low = 0, high = pages.count
        while low < high {
            let middle = (low + high) / 2
            if pages[middle].offset <= offset { low = middle + 1 } else { high = middle }
        }
        return min(max(0, low - 1), max(0, pages.count - 1))
    }
    static func chapterOffset(_ chapter: ReaderChapter, pages: [ReadingPage], length: Int) -> Int {
        let fallback = pages.isEmpty ? 0 : pages[min(max(0, chapter.location), pages.count - 1)].offset
        return min(max(0, chapter.offset >= 0 ? chapter.offset : fallback), max(0, length - 1))
    }
    static func adjacentChapterIndex(starts: [Int], position: Int, direction: Int) -> Int? {
        guard direction != 0 else { return nil }
        let current = starts.lastIndex { $0 <= position }
        let target = current.map { $0 + (direction > 0 ? 1 : -1) } ?? (direction > 0 ? 0 : -1)
        return starts.indices.contains(target) ? target : nil
    }
    static func chapterSnapshot(markers: [(offset: Int, title: String)], position: Int,
                                length: Int, fallbackTitle: String) -> (title: String, progress: Double) {
        guard length > 0 else { return (fallbackTitle, 0) }
        let sorted = markers.filter { $0.offset >= 0 && $0.offset < length }.sorted { $0.offset < $1.offset }
        let position = min(max(0, position), length)
        guard let index = sorted.lastIndex(where: { $0.offset <= position }) else {
            return (fallbackTitle, ReaderChapterProgress.fraction(position: position, start: 0,
                                                                  end: sorted.first?.offset ?? length))
        }
        let end = sorted.indices.contains(index + 1) ? sorted[index + 1].offset : length
        return (sorted[index].title, ReaderChapterProgress.fraction(position: position, start: sorted[index].offset, end: end))
    }
}
