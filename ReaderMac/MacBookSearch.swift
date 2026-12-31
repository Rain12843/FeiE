import SwiftUI
import AppKit

struct MacBookSearchHit: Identifiable {
    let range: NSRange
    let chapter: String
    let paragraph: String
    var id: Int { range.location }
}

struct MacBookSearchResults {
    let hits: [MacBookSearchHit]
    let limited: Bool
}

enum MacBookSearch {
    static func find(_ query: String, in text: String, chapters: [MacEPUBChapter], limit: Int = 500) -> MacBookSearchResults {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, limit > 0 else { return .init(hits: [], limited: false) }
        let source = text as NSString
        let ordered = chapters.sorted { $0.offset < $1.offset }
        var hits: [MacBookSearchHit] = []
        var cursor = 0
        while cursor < source.length && !Task.isCancelled {
            let match = source.range(of: keyword, options: .caseInsensitive,
                range: NSRange(location: cursor, length: source.length - cursor))
            guard match.location != NSNotFound else { break }
            if hits.count == limit { return .init(hits: hits, limited: true) }
            var lo = 0, hi = ordered.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if ordered[mid].offset <= match.location { lo = mid + 1 } else { hi = mid }
            }
            let title = lo > 0 ? ordered[lo - 1].title : "正文"
            let paragraph = source.paragraphRange(for: match)
            // Keep very long unbroken paragraphs bounded, centered on the match.
            let start = paragraph.length <= 800 ? paragraph.location : max(paragraph.location, match.location - 160)
            let end = min(NSMaxRange(paragraph), max(start + 800, NSMaxRange(match)))
            let excerpt = source.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
            let preview = (excerpt.location > paragraph.location ? "…" : "")
                + source.substring(with: excerpt).trimmingCharacters(in: .whitespacesAndNewlines)
                + (NSMaxRange(excerpt) < NSMaxRange(paragraph) ? "…" : "")
            hits.append(.init(range: match, chapter: title, paragraph: preview))
            cursor = max(NSMaxRange(match), NSMaxRange(paragraph))
        }
        return .init(hits: hits, limited: false)
    }
}

struct MacBookSearchSheet: View {
    let text: String
    let chapters: [MacEPUBChapter]
    @Binding var query: String
    let onSelect: (MacBookSearchHit) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var result = MacBookSearchResults(hits: [], limited: false)
    @State private var loading = false
    @State private var completedQuery = ""
    @FocusState private var focused: Bool

    private var keyword: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var current: Bool { completedQuery == keyword }
    private func highlighted(_ paragraph: String) -> AttributedString {
        let value = NSMutableAttributedString(string: paragraph)
        let source = paragraph as NSString
        var cursor = 0
        while !keyword.isEmpty && cursor < source.length {
            let match = source.range(of: keyword, options: .caseInsensitive,
                range: NSRange(location: cursor, length: source.length - cursor))
            guard match.location != NSNotFound else { break }
            value.addAttributes([.foregroundColor: NSColor.systemBlue,
                .backgroundColor: NSColor.systemYellow.withAlphaComponent(0.2)], range: match)
            cursor = NSMaxRange(match)
        }
        return (try? AttributedString(value, including: \.appKit)) ?? AttributedString(paragraph)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("全文搜索").font(.headline)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            TextField("输入关键词，查看所属章节和段落", text: $query)
                .textFieldStyle(.roundedBorder).focused($focused)
            if keyword.isEmpty {
                ContentUnavailableView("搜索书中内容", systemImage: "magnifyingglass")
            } else if loading || !current {
                ProgressView("正在搜索…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if result.hits.isEmpty {
                ContentUnavailableView.search(text: keyword)
            } else {
                Text(result.limited ? "显示前 500 个匹配段落，请细化关键词" : "找到 \(result.hits.count) 个匹配段落")
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(result.hits) { hit in
                            Button {
                                onSelect(hit)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 7) {
                                    Label(hit.chapter, systemImage: "book").font(.headline).foregroundStyle(.primary)
                                    Text(highlighted(hit.paragraph)).font(.body).foregroundStyle(.primary)
                                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("跳转到该段落")
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(20).frame(minWidth: 420, idealWidth: 620, maxWidth: 760, minHeight: 400, idealHeight: 560)
        .onAppear { focused = true }
        .task(id: keyword) {
            let term = keyword
            result = .init(hits: [], limited: false)
            guard !term.isEmpty else { completedQuery = term; loading = false; return }
            loading = true
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            let text = text, chapters = chapters
            let worker = Task.detached(priority: .userInitiated) {
                MacBookSearch.find(term, in: text, chapters: chapters)
            }
            let found = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            result = found; completedQuery = term; loading = false
        }
    }
}
