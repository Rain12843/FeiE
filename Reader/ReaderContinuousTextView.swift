import SwiftUI
import UIKit

// MARK: - Continuous reading engine (iOS 17+)
// Unlike the horizontal pager, this renderer never consumes ReadingPage slices.
// TextKit 2 owns the viewport layout and its line-fragment caches. All navigation,
// search, bookmarks and history use absolute UTF-16 offsets in the source document.
struct ReaderContinuousTextView: UIViewRepresentable {
    let bookID: UUID
    let sourceRevision: UUID
    let text: String
    let fontSize: CGFloat
    let isDark: Bool
    let publisherLayout: Bool
    let headings: [EPUBParser.Heading]
    let styles: [EPUBParser.StyleRange]
    let horizontalInset: CGFloat
    let initialOffset: Int?
    let jumpID: UUID?
    let jumpOffset: Int?
    var viewportDirection: Int? = nil
    let searchMatch: NSRange?
    let highlightedParagraph: NSRange?
    let onSingleTap: () -> Void
    let onDoubleTap: (Int) -> Void
    let onVisiblePosition: (Int) -> Void
    let onUserScrollPosition: (Int) -> Void
    let onUserScrollActivity: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        // TextKit 2 performs viewport-oriented text layout and caches text fragments.
        // It avoids one SwiftUI/CoreText canvas and GeometryReader per paginated page.
        let view = UITextView(usingTextLayoutManager: true)
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = true
        view.showsVerticalScrollIndicator = true
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .none
        view.contentInsetAdjustmentBehavior = .never
        view.textContainer.lineFragmentPadding = 0
        view.textContainerInset = UIEdgeInsets(top: 10, left: horizontalInset,
                                                bottom: 53, right: horizontalInset)
        view.textDragInteraction?.isEnabled = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        let single = UITapGestureRecognizer(target: context.coordinator,
                                             action: #selector(Coordinator.singleTapped(_:)))
        single.cancelsTouchesInView = false
        let double = UITapGestureRecognizer(target: context.coordinator,
                                             action: #selector(Coordinator.doubleTapped(_:)))
        double.numberOfTapsRequired = 2
        double.cancelsTouchesInView = false
        single.require(toFail: double)
        view.addGestureRecognizer(single)
        view.addGestureRecognizer(double)
        context.coordinator.attach(view)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        let inset = UIEdgeInsets(top: 10, left: horizontalInset, bottom: 53,
                                 right: horizontalInset)
        if view.textContainerInset != inset { view.textContainerInset = inset }
        view.indicatorStyle = isDark ? .white : .black
        let key = "\(bookID.uuidString)|\(sourceRevision.uuidString)|\(fontSize)|\(isDark)|\(publisherLayout)"
        if coordinator.requestedBaseKey != key {
            coordinator.prepare(key: key, initialOffset: initialOffset)
        } else {
            coordinator.applyPendingJumpIfNeeded()
        }
        coordinator.updateSpokenHighlight(highlightedParagraph)
        coordinator.updateSearchHighlight(searchMatch)
    }

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        coordinator.detach()
        view.delegate = nil
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIScrollViewDelegate {
        var parent: ReaderContinuousTextView
        weak var textView: UITextView?
        var requestedKey: String?
        var requestedBaseKey: String?
        private var appliedKey: String?
        private var windowStart = 0
        private var windowEnd = 0
        private var awaitingVerifiedPosition = false
        // A large book is rendered in bounded, overlapping text windows. The
        // public Reader location remains an ABSOLUTE UTF-16 offset.
        private static let edgeGuardUTF16 = 700
        private var buildToken = UUID()
        private var isProgrammaticScroll = false
        private var isUserDragging = false
        private var lastJumpID: UUID?
        private var deferredOffset: Int?
        private var navigationToken = UUID()
        private var previouslyHighlighted: NSRange?
        private var previouslySelectedSearch: NSRange?
        // Keep the unhighlighted formatting so original EPUB link colors survive narration.
        private var unhighlightedText: NSAttributedString?
        private var lastVisibleReport: TimeInterval = 0
        private var lastReportedOffset: Int?
        private var preparedDocumentIdentity: String?
        // Keep styled documents across view recreation, bounded by memory pressure.
        private static let styledCache: NSCache<NSString, NSAttributedString> = {
            let cache = NSCache<NSString, NSAttributedString>()
            cache.totalCostLimit = 24 * 1024 * 1024
            cache.countLimit = 3
            return cache
        }()

        init(_ parent: ReaderContinuousTextView) { self.parent = parent }
        func attach(_ view: UITextView) {
            textView = view
            NotificationCenter.default.addObserver(self, selector: #selector(flushVisiblePosition),
                                                   name: UIApplication.didEnterBackgroundNotification,
                                                   object: nil)
        }

        func detach() {
            // Mode changes retire all queued layout, navigation and position reports.
            buildToken = UUID()
            navigationToken = UUID()
            requestedKey = nil
            requestedBaseKey = nil
            appliedKey = nil
            unhighlightedText = nil
            isUserDragging = false
            textView = nil
            NotificationCenter.default.removeObserver(self)
        }

        deinit { NotificationCenter.default.removeObserver(self) }

        @objc private func flushVisiblePosition() { publishVisiblePosition(force: true) }

        // UIKit range arithmetic is UTF-16, matching the existing Reader history keys.
        static func clamped(_ position: Int, length: Int) -> Int {
            guard length > 0 else { return 0 }
            return min(max(0, position), length - 1)
        }

        func currentOffset() -> Int? {
            guard let view = textView, requestedKey == appliedKey,
                  view.attributedText.length > 0 else { return nil }
            // UITextInput points and caret rectangles use content coordinates.
            // A scrolled UITextView has a non-zero bounds origin.
            let screenPoint = CGPoint(x: view.bounds.minX + view.textContainerInset.left + view.textContainer.lineFragmentPadding + parent.fontSize * 2 + 1,
                                      y: view.bounds.minY + view.textContainerInset.top + parent.fontSize / 2)
            if let location = view.closestPosition(to: screenPoint) {
                // Persist the line start, not a character selected by an arbitrary
                // horizontal hit point; otherwise each recreation creeps forward.
                let line = view.tokenizer.rangeEnclosingPosition(location, with: .line,
                    inDirection: UITextDirection(rawValue: UITextStorageDirection.forward.rawValue))
                let local = Self.clamped(view.offset(from: view.beginningOfDocument,
                                                       to: line?.start ?? location),
                                         length: view.attributedText.length)
                return ReaderContinuousWindowing.absolute(local: local, windowStart: windowStart)
            }
            // A UITextView may have no hit-testable glyph before the first
            // viewport layout. Never convert that transient state to offset 0.
            return nil
        }

        // Restrict TextKit 2 layout to a nearby window. A 3-million-character
        // EPUB cannot reliably jump directly into an unlaid-out whole-book view.
        private func buildWindow(key baseKey: String, anchor: Int,
                                 initialOffset: Int?) {
            let source = parent.text as NSString
            guard source.length > 0 else { return }
            let window = ReaderContinuousWindowing.range(for: anchor, in: source)
            let windowKey = "\(baseKey)|window=\(window.location)-\(NSMaxRange(window))"
            requestedBaseKey = baseKey
            requestedKey = windowKey
            windowStart = window.location
            windowEnd = NSMaxRange(window)
            deferredOffset = Self.clamped(anchor, length: source.length)
            awaitingVerifiedPosition = true
            lastReportedOffset = nil
            let token = UUID()
            buildToken = token
            let fragment = source.substring(with: window)
            // EPUB styles and chapter headings use absolute coordinates;
            // clip and rebase them to the local text window.
            let styles = parent.styles.compactMap { span -> EPUBParser.StyleRange? in
                let lower = max(span.offset, window.location)
                let upper = min(span.offset + span.length, NSMaxRange(window))
                guard upper > lower else { return nil }
                return EPUBParser.StyleRange(offset: lower - window.location,
                     length: upper - lower, kind: span.kind,
                     destination: span.destination)
            }
            let headings = parent.headings.compactMap { heading -> EPUBParser.Heading? in
                guard heading.offset >= window.location,
                      heading.offset < NSMaxRange(window) else { return nil }
                return EPUBParser.Heading(title: heading.title,
                    offset: heading.offset - window.location,
                    level: heading.level)
            }
            if let cached = Self.styledCache.object(forKey: windowKey as NSString) {
                install(cached, key: windowKey, token: token, initialOffset: initialOffset)
                return
            }
            let size = parent.fontSize
            let dark = parent.isDark
            let publisherLayout = parent.publisherLayout
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let attributed = ReaderContinuousTextLayout.make(
                    text: fragment, size: size, isDark: dark,
                    publisherLayout: publisherLayout, headings: headings, styles: styles)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.buildToken == token,
                          self.requestedKey == windowKey else { return }
                    let cost = min(Int.max / 4, attributed.length * 5)
                    Self.styledCache.setObject(attributed, forKey: windowKey as NSString,
                                               cost: cost)
                    self.install(attributed, key: windowKey, token: token,
                                 initialOffset: initialOffset)
                }
            }
        }

        func prepare(key: String, initialOffset: Int?) {
            let identity = "\(parent.bookID.uuidString)|\(parent.sourceRevision.uuidString)"
            let sameDocument = preparedDocumentIdentity == identity
            // During font or theme reflow, never read an unverified 0 from a
            // failed layout. Keep the previously confirmed absolute anchor.
            let retain = sameDocument
                ? (awaitingVerifiedPosition ? (deferredOffset ?? initialOffset ?? 0)
                     : (currentOffset() ?? deferredOffset ?? initialOffset ?? 0))
                : (initialOffset ?? 0)
            preparedDocumentIdentity = identity
            buildWindow(key: key, anchor: retain,
                        initialOffset: initialOffset)
        }

        private func install(_ attributed: NSAttributedString, key: String,
                             token: UUID, initialOffset: Int?) {
            guard buildToken == token, requestedKey == key,
                  let view = textView else { return }
            isProgrammaticScroll = true
            view.attributedText = attributed
            unhighlightedText = attributed.copy() as? NSAttributedString
            // A new segment must begin from the top of its own text container,
            // not inherit the previous segment's pixel offset.
            view.setContentOffset(CGPoint(x: 0, y: -view.adjustedContentInset.top),
                                  animated: false)
            previouslyHighlighted = nil
            previouslySelectedSearch = nil
            appliedKey = key
            updateSpokenHighlight(parent.highlightedParagraph)
            updateSearchHighlight(parent.searchMatch)
            isProgrammaticScroll = false
            // At this point SwiftUI may not have measured the UITextView yet.
            // scrollRangeToVisible on a zero-sized view silently leaves it at 0.
            // Never publish the desired offset as if it were already visible.
            let restored = deferredOffset ?? initialOffset ?? 0
            requestNavigation(to: restored, match: nil)
            applyPendingJumpIfNeeded()
        }

        // Restores source EPUB formatting exactly, including link styles. Only the
        // changed text ranges are touched; TextKit 2 retains its current layout.
        private func restoreSourceStyle(in range: NSRange, storage: NSTextStorage) {
            guard let original = unhighlightedText,
                  ReaderContinuousTextLayout.safeRange(range, length: original.length) else { return }
            for key in [NSAttributedString.Key.foregroundColor, .backgroundColor,
                        .underlineStyle, .underlineColor] {
                original.enumerateAttribute(key, in: range, options: []) { value, subrange, _ in
                    if let value { storage.addAttribute(key, value: value, range: subrange) }
                    else { storage.removeAttribute(key, range: subrange) }
                }
            }
        }

        private func displayHighlights(spoken: NSRange?, search: NSRange?) {
            guard let view = textView, requestedKey == appliedKey else { return }
            let length = view.textStorage.length
            let changed = [previouslyHighlighted, previouslySelectedSearch,
                           spoken, search].compactMap { $0 }.filter {
                ReaderContinuousTextLayout.safeRange($0, length: length)
            }
            let storage = view.textStorage
            storage.beginEditing()
            for affected in changed { restoreSourceStyle(in: affected, storage: storage) }
            // Match ReaderPageCanvas: blue speech text by day, gold by night;
            // search matches are orange and underlined, with search taking priority.
            if let spoken {
                storage.addAttribute(.foregroundColor,
                    value: ReaderHighlightPalette.spoken(isDark: parent.isDark),
                    range: spoken)
            }
            if let search {
                storage.addAttributes([
                    .foregroundColor: ReaderHighlightPalette.search,
                    .underlineColor: ReaderHighlightPalette.search,
                    .underlineStyle: NSUnderlineStyle.single.rawValue
                ], range: search)
            }
            storage.endEditing()
            previouslyHighlighted = spoken
            previouslySelectedSearch = search
        }

        func updateSpokenHighlight(_ requested: NSRange?) {
            guard let view = textView, requestedKey == appliedKey else { return }
            let total = view.textStorage.length
            let next: NSRange? = requested.flatMap {
                let begin = max($0.location, windowStart)
                let end = min(NSMaxRange($0), windowStart + total)
                return end > begin ? NSRange(location: begin - windowStart,
                                             length: end - begin) : nil
            }
            guard previouslyHighlighted != next else { return }
            displayHighlights(spoken: next, search: previouslySelectedSearch)
        }

        func updateSearchHighlight(_ requested: NSRange?) {
            guard let view = textView, requestedKey == appliedKey else { return }
            let total = view.textStorage.length
            let next: NSRange? = requested.flatMap {
                let translated = NSRange(location: $0.location - windowStart,
                                         length: $0.length)
                return ReaderContinuousTextLayout.safeRange(translated, length: total)
                    ? translated : nil
            }
            guard previouslySelectedSearch != next else { return }
            displayHighlights(spoken: previouslyHighlighted, search: next)
        }

        func applyPendingJumpIfNeeded() {
            guard requestedKey == appliedKey, let jumpID = parent.jumpID,
                  jumpID != lastJumpID else { return }
            if let direction = parent.viewportDirection {
                lastJumpID = jumpID
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.parent.jumpID == jumpID,
                          self.requestedKey == self.appliedKey else { return }
                    self.moveViewport(direction)
                }
            } else if let offset = parent.jumpOffset {
                lastJumpID = jumpID
                requestNavigation(to: offset, match: parent.searchMatch)
            }
        }

        func moveViewport(_ direction: Int) {
            guard direction != 0, let view = textView, requestedKey == appliedKey else { return }
            navigationToken = UUID()
            awaitingVerifiedPosition = false
            view.layoutIfNeeded()
            let minimum = -view.adjustedContentInset.top
            let maximum = max(minimum, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
            let distance = max(parent.fontSize, view.bounds.height - view.textContainerInset.top - view.textContainerInset.bottom - parent.fontSize * 2)
            let target = min(maximum, max(minimum, view.contentOffset.y + (direction > 0 ? distance : -distance)))
            isUserDragging = true
            view.setContentOffset(CGPoint(x: view.contentOffset.x, y: target), animated: false)
            finishUserScroll()
        }

        private func requestNavigation(to offset: Int, match: NSRange?) {
            let absolute = Self.clamped(offset, length: (parent.text as NSString).length)
            if absolute < windowStart || absolute >= windowEnd {
                guard let base = requestedBaseKey else { return }
                // A search or TOC jump to a distant chapter loads only that
                // chapter neighborhood. The old entire-book UITextView could
                // never reliably materialize the requested far-away glyphs.
                buildWindow(key: base, anchor: absolute,
                            initialOffset: absolute)
                return
            }
            deferredOffset = absolute
            awaitingVerifiedPosition = true
            let token = UUID()
            navigationToken = token
            let key = requestedKey
            func attempt(_ number: Int) {
                guard self.navigationToken == token, self.requestedKey == key,
                      self.appliedKey == key, let view = self.textView else { return }
                if view.bounds.width < 80 || view.bounds.height < 80 || view.window == nil {
                    if number < 35 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                            attempt(number + 1)
                        }
                    } else {
                        #if DEBUG
                        print("[ReaderLocation] 等待视图布局：目标=\(absolute)，宽=\(view.bounds.width)，高=\(view.bounds.height)")
                        #endif
                    }
                    return
                }
                self.scroll(to: absolute, match: match)
                let actual = self.currentOffset()
                let local = absolute - self.windowStart
                let textPosition = view.position(from: view.beginningOfDocument, offset: local)
                let rect = textPosition.map { view.caretRect(for: $0) } ?? .null
                // Do NOT use just rect.minY==0: TextKit 2 can return a fake
                // zero-origin caret for an unlaid-out target fragment.
                let geometryIsValid = !rect.isNull && rect.minY.isFinite && rect.maxY.isFinite &&
                    rect.height > 0 && rect.maxY >= view.bounds.minY - 25 &&
                    rect.minY <= view.bounds.maxY + 25
                let nearRequested = actual.map { abs($0 - absolute) < 260 } ?? false
                // TextKit may refine estimated fragment positions after scrolling.
                // Being within 260 characters is not enough: wait until the actual
                // target line is aligned, or repeated reflows creep by one line.
                let topError = rect.minY - view.bounds.minY - view.textContainerInset.top
                let bottomLimit = max(-view.adjustedContentInset.top,
                    view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
                let isClampedAtEnd = abs(view.contentOffset.y - bottomLimit) < 1 && topError >= 0
                let aligned = abs(topError) < 2 || isClampedAtEnd
                if geometryIsValid && nearRequested && aligned {
                    self.awaitingVerifiedPosition = false
                    #if DEBUG
                    print("[ReaderLocation] 定位确认：目标=\(absolute)，实际=\(actual ?? -1)，窗口=\(self.windowStart)...\(self.windowEnd)")
                    #endif
                    self.publishVisiblePosition(force: true)
                    return
                }
                if number < 16 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.075) {
                        attempt(number + 1)
                    }
                } else {
                    #if DEBUG
                    print("[ReaderLocation] 定位未完成：目标=\(absolute)，实际=\(actual ?? -1)，窗口=\(self.windowStart)...\(self.windowEnd)，scrollY=\(view.contentOffset.y)")
                    #endif
                    // Preserve the last good absolute anchor; unlaid-out 0 is
                    // not a new reading position.
                }
            }
            DispatchQueue.main.async { attempt(0) }
        }

        private func scroll(to requested: Int, match: NSRange?) {
            guard let view = textView, view.attributedText.length > 0 else { return }
            let local = max(0, min(requested - windowStart, view.attributedText.length - 1))
            let exactMatch = match.flatMap { candidate -> NSRange? in
                let translated = NSRange(location: candidate.location - windowStart,
                                         length: candidate.length)
                return candidate.location == requested &&
                    ReaderContinuousTextLayout.safeRange(translated,
                        length: view.attributedText.length) ? translated : nil
            }
            let target = exactMatch ?? NSRange(location: local, length: 0)
            isProgrammaticScroll = true
            view.layoutIfNeeded()
            // Ensure the bounded target range is laid out before asking UIKit
            // to scroll there. This is inexpensive for a 30k UTF-16 window,
            // unlike ensuring 3+ million characters in a single text view.
            if let layout = view.textLayoutManager,
               let content = layout.textContentManager,
               let location = content.location(layout.documentRange.location,
                                               offsetBy: local) {
                layout.ensureLayout(for: NSTextRange(location: location))
            }
            view.scrollRangeToVisible(target)
            view.layoutIfNeeded()
            if let position = view.position(from: view.beginningOfDocument, offset: local) {
                let rect = view.caretRect(for: position)
                if !rect.isNull, rect.minY.isFinite, rect.maxY.isFinite, rect.height > 0 {
                    let proposed = rect.minY - view.textContainerInset.top
                    let limit = max(-view.adjustedContentInset.top,
                        view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
                    if proposed.isFinite && limit.isFinite {
                        view.setContentOffset(CGPoint(x: 0,
                            y: max(-view.adjustedContentInset.top, min(proposed, limit))),
                            animated: false)
                        view.layoutIfNeeded()
                    }
                }
            }
            isProgrammaticScroll = false
        }

        // Continuous viewport observer. Reports only a bounded number of times
        // during scroll, plus an exact final sample when movement ends.
        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if isUserDragging && !isProgrammaticScroll {
                publishVisiblePosition(force: false)
            }
        }

        private func publishVisiblePosition(force: Bool, override: Int? = nil) {
            guard requestedKey == appliedKey, !isProgrammaticScroll,
                  (!awaitingVerifiedPosition || isUserDragging) else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if !force && now - lastVisibleReport < 0.18 { return }
            guard let value = override ?? currentOffset() else { return }
            guard force || value != lastReportedOffset else { return }
            lastVisibleReport = now
            lastReportedOffset = value
            // UIKit can invoke this while SwiftUI is updating UIViewRepresentable.
            // Publish on the next main-loop pass, discarding obsolete jumps/events.
            let key = requestedKey
            let jump = parent.jumpID
            DispatchQueue.main.async { [weak self] in
                guard let self, self.requestedKey == key,
                      self.parent.jumpID == jump, self.lastReportedOffset == value else { return }
                self.parent.onVisiblePosition(value)
            }
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            navigationToken = UUID()
            awaitingVerifiedPosition = false
            isUserDragging = true
            parent.onUserScrollActivity(true)
        }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView,
                                      willDecelerate decelerate: Bool) {
            if !decelerate { finishUserScroll() }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishUserScroll() }
        private func finishUserScroll() {
            guard isUserDragging else { return }
            isUserDragging = false
            // Clear gesture state BEFORE committing the page metadata; otherwise
            // the Reader pageIndex observer may ignore its own programmatic flag.
            publishVisiblePosition(force: true)
            parent.onUserScrollActivity(false)
            if !isProgrammaticScroll, let offset = currentOffset() {
                parent.onUserScrollPosition(offset)
                let local = offset - windowStart
                let remaining = windowEnd - offset
                if windowStart > 0 && local < Self.edgeGuardUTF16 ||
                   windowEnd < (parent.text as NSString).length &&
                    remaining < Self.edgeGuardUTF16 {
                    // Recenter to permit unlimited up/down scrolling with no
                    // full-book layout or dependence on CoreText page numbers.
                    if let base = requestedBaseKey {
                        buildWindow(key: base, anchor: offset,
                                    initialOffset: offset)
                    }
                }
            }
        }

        @objc func singleTapped(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended else { return }
            parent.onSingleTap()
        }
        @objc func doubleTapped(_ gesture: UITapGestureRecognizer) {
            guard let view = textView, gesture.state == .ended,
                  let position = view.closestPosition(to: gesture.location(in: view)) else { return }
            let offset = view.offset(from: view.beginningOfDocument, to: position)
            parent.onDoubleTap(windowStart + Self.clamped(offset, length: view.attributedText.length))
        }
    }
}

// Bounded UTF-16 source windows keep TextKit 2 navigation local even for
// multi-million-character novels. All externally reported offsets are absolute.
enum ReaderContinuousWindowing {
    static let precedingUTF16 = 1400
    static let followingUTF16 = 32000

    static func range(for anchor: Int, in source: NSString) -> NSRange {
        let length = source.length
        guard length > 0 else { return NSRange(location: 0, length: 0) }
        let target = min(max(0, anchor), length - 1)
        let tentativeStart = max(0, target - precedingUTF16)
        let tentativeEnd = min(length, target + followingUTF16)
        let start = tentativeStart == 0 ? 0 :
            source.rangeOfComposedCharacterSequence(at: tentativeStart).location
        let end = tentativeEnd >= length ? length :
            NSMaxRange(source.rangeOfComposedCharacterSequence(at: tentativeEnd))
        return NSRange(location: start, length: max(0, end - start))
    }

    static func absolute(local: Int, windowStart: Int) -> Int {
        windowStart + max(0, local)
    }
}

// MARK: - Dedicated continuous text styling. Pagination and page-size caches are NOT used.
// TextKit 2 caches viewport fragments; the coordinator reuses the attributed document until
// the book, font size, or effective theme actually changes.
enum ReaderContinuousTextLayout {
    static func safeRange(_ range: NSRange, length: Int) -> Bool {
        range.location >= 0 && range.length > 0 && range.location <= length &&
        range.length <= length - range.location
    }

    static func make(text: String, size: CGFloat, isDark: Bool,
                     publisherLayout: Bool,
                     headings: [EPUBParser.Heading],
                     styles: [EPUBParser.StyleRange]) -> NSAttributedString {
        let font = UIFont(name: "PingFangSC-Regular", size: size) ?? .systemFont(ofSize: size)
        let headingFont = UIFont(name: "PingFangSC-Semibold",
                                 size: size * (publisherLayout ? 1.12 : 1.22))
            ?? .boldSystemFont(ofSize: size * 1.15)
        let mediumFont = UIFont(name: "PingFangSC-Medium", size: size) ?? .systemFont(ofSize: size, weight: .medium)
        let color: UIColor = isDark ? .white : .black
        let normal = NSMutableParagraphStyle()
        normal.firstLineHeadIndent = size * 2
        normal.lineSpacing = size * (publisherLayout ? 0.23 : 0.13)
        normal.paragraphSpacing = size * (publisherLayout ? 0.38 : 0.18)
        let heading = normal.mutableCopy() as! NSMutableParagraphStyle
        heading.firstLineHeadIndent = 0
        heading.paragraphSpacing = size * (publisherLayout ? 0.66 : 0.42)
        let centered = heading.mutableCopy() as! NSMutableParagraphStyle
        centered.alignment = .center
        let badgeStyle = centered.mutableCopy() as! NSMutableParagraphStyle
        badgeStyle.lineSpacing = size * 0.03
        badgeStyle.paragraphSpacing = size * 0.12
        let titleFont = UIFont(name: "PingFangSC-Semibold", size: size * 1.45)
            ?? .boldSystemFont(ofSize: size * 1.45)
        let partNameFont = UIFont(name: "PingFangSC-Semibold", size: size * 1.65)
            ?? .boldSystemFont(ofSize: size * 1.65)
        let numberFont = UIFont(name: "PingFangSC-Semibold", size: size * 1.26)
            ?? .boldSystemFont(ofSize: size * 1.26)
        let chapterNameFont = UIFont(name: "PingFangSC-Semibold", size: size * 1.43)
            ?? .boldSystemFont(ofSize: size * 1.43)
        let badgeFont = UIFont(name: "PingFangSC-Regular", size: size * 0.70)
            ?? .systemFont(ofSize: size * 0.70)
        let badgeColor = UIColor(white: isDark ? 0.66 : 0.42, alpha: 1)
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: normal
        ])
        let length = result.length
        // Keep all published XHTML spans in original UTF-16 coordinate space.
        if !styles.isEmpty {
            for span in styles {
                let range = NSRange(location: span.offset, length: span.length)
                guard safeRange(range, length: length) else { continue }
                switch span.kind {
                case "chapter": result.addAttributes([.font: headingFont, .paragraphStyle: heading], range: range)
                case "partTitle": result.addAttributes([.font: titleFont, .paragraphStyle: centered], range: range)
                case "partName": result.addAttributes([.font: partNameFont, .paragraphStyle: centered], range: range)
                case "chapterBadge": result.addAttributes([.font: badgeFont, .foregroundColor: badgeColor, .paragraphStyle: badgeStyle], range: range)
                case "chapterNumber": result.addAttributes([.font: numberFont, .paragraphStyle: centered], range: range)
                case "chapterName": result.addAttributes([.font: chapterNameFont, .paragraphStyle: centered], range: range)
                case "centered": result.addAttribute(.paragraphStyle, value: centered, range: range)
                case "emphasized": result.addAttribute(.font, value: mediumFont, range: range)
                default: break
                }
            }
        } else {
            let regex = try? NSRegularExpression(
                pattern: #"^[ \t]*(?:第[0-9一二三四五六七八九十百千万零〇两]+[卷部章回节篇][^\n]{0,32}|卷[一二三四五六七八九十0-9]+[^\n]{0,30}|序章|楔子|前言|后记|尾声|终章|Chapter\s*\d+[^\n]{0,32}|Prologue|Epilogue)[ \t]*$"#,
                options: [.anchorsMatchLines, .caseInsensitive])
            for hit in regex?.matches(in: text, range: NSRange(location: 0, length: length)) ?? [] {
                result.addAttributes([.font: headingFont, .paragraphStyle: heading], range: hit.range)
            }
            let original = text as NSString
            for item in headings {
                let range = NSRange(location: item.offset, length: (item.title as NSString).length)
                guard safeRange(range, length: length), original.substring(with: range) == item.title else { continue }
                result.addAttributes([.font: headingFont, .paragraphStyle: heading], range: range)
            }
        }
        return result
    }
}


// MARK: - Scroll-mode chapter index (independent of CoreText pagination)
// Every chapter owns an absolute UTF-16 offset. Multiple chapters may share
// one horizontal page, but the continuous TOC never relies on page numbers.
enum ReaderContinuousChapterIndex {
    private static let pattern = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:第[0-9一二三四五六七八九十百千万零〇两]+[卷部章回节篇](?:[ \t·：:—-]*[^\n]{0,32})?|卷[一二三四五六七八九十0-9]+(?:[ \t·：:—-]*[^\n]{0,30})?|序章|楔子|前言|后记|尾声|终章|Chapter[ \t]*\d+[^\n]{0,32}|Part[ \t]*[0-9IVXivx]+[^\n]{0,30}|Prologue|Epilogue)[ \t]*$"#,
        options: [.anchorsMatchLines, .caseInsensitive]
    )

    static func make(text: String, headings: [EPUBParser.Heading],
                     styles: [EPUBParser.StyleRange]) -> [ReaderChapter] {
        let original = text as NSString
        let length = original.length
        guard length > 0 else { return [] }
        var candidates: [(Int, String, Int)] = []
        if !headings.isEmpty {
            for item in headings where item.offset >= 0 && item.offset < length {
                candidates.append((item.offset, item.title, item.level))
            }
        } else if !styles.isEmpty {
            for span in styles where span.kind == "chapter" && span.offset >= 0 &&
                span.length > 0 && span.offset <= length - span.length {
                let rawTitle = original.substring(with: NSRange(location: span.offset,
                    length: min(span.length, 120)))
                let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty {
                    candidates.append((span.offset, title, 1))
                }
            }
        } else {
            // TXT mode: inspect complete lines without creating screen-sized pages.
            for hit in pattern.matches(in: text, range: NSRange(location: 0, length: length)) {
                let title = original.substring(with: hit.range)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty {
                    let isVolume = title.range(
                        of: #"^(?:第[0-9一二三四五六七八九十百千万零〇两]+[卷部]|卷[一二三四五六七八九十0-9]+|Part\s*[0-9IVXivx]+)"#,
                        options: [.regularExpression, .caseInsensitive]) != nil
                    candidates.append((hit.range.location, title, isVolume ? 0 : 1))
                }
            }
        }
        var result: [ReaderChapter] = []
        var seen = Set<Int>()
        for (offset, title, level) in candidates.sorted(by: { $0.0 < $1.0 }) {
            guard seen.insert(offset).inserted else { continue }
            result.append(ReaderChapter(id: result.count, title: title,
                                        location: 0, level: level, offset: offset))
        }
        if result.isEmpty {
            return [ReaderChapter(id: 0, title: "开始阅读", location: 0, offset: 0)]
        }
        if result[0].offset > 0 {
            result.insert(ReaderChapter(id: -1, title: "开始阅读", location: 0,
                                        level: 0, offset: 0), at: 0)
        }
        return result
    }
}
