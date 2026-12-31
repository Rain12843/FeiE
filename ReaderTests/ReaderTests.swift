import Testing
import UIKit
import SwiftUI
import MediaPlayer
@testable import Reader

@Suite(.serialized)
struct ReaderTests {
    @Test func pageLayoutCachesAreSeparatedByFontAndViewport() {
        let book = UUID()
        let small = ReaderLayoutCache.url(for: book, size: 16, width: 350, height: 670)
        let large = ReaderLayoutCache.url(for: book, size: 22, width: 350, height: 670)
        let narrower = ReaderLayoutCache.url(for: book, size: 16, width: 320, height: 670)
        #expect(small != large)
        #expect(small != narrower)
        #expect(small == ReaderLayoutCache.url(for: book, size: 16, width: 350, height: 670))
    }

    @Test @MainActor func speechColorsMatchPagedReaderInBothThemes() {
        #expect(ReaderHighlightPalette.spoken(isDark: false).isEqual(
                UIColor(red: 0.06, green: 0.39, blue: 0.85, alpha: 1)))
        #expect(ReaderHighlightPalette.spoken(isDark: true).isEqual(
                UIColor(red: 1.0, green: 0.74, blue: 0.22, alpha: 1)))
    }

    @Test func nativeMediaPresentationIsUsedOnEveryDevice() {
        #expect(ReaderPlaybackSurfacePolicy.surface == .systemNowPlaying)
    }

    @Test @MainActor func nativeCommandsNeverReplayOnUnlock() {
        let router = ReaderLiveActivityCommandRouter.shared
        let id = UUID().uuidString
        var commands: [ReaderLiveActivityCommand] = []
        router.register(bookID: id) { commands.append($0) }
        defer { router.unregister(bookID: id) }
        #expect(!router.executeIfReady(.playbackPause, bookID: id))
        router.markReady(bookID: id)
        #expect(commands.isEmpty)
        #expect(!router.executeIfReady(.playbackPause, bookID: "stale-book"))
        #expect(router.executeIfReady(.playbackPause, bookID: id))
        #expect(commands == [.playbackPause])
    }
    @Test func backgroundAudioIsEnabled() {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        #expect(modes.contains("audio"))
    }

    @Test @MainActor func coverIsSmallEnoughForLiveActivity() throws {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: container) }
        let id = "regression-cover"
        let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 900)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 900))
        }
        #expect(ReaderLiveActivityCoverStore.save(image: image, title: "测试书籍", bookID: id, containerURL: container))
        let saved = try #require(ReaderLiveActivityCoverStore.loadImage(
            fileName: ReaderLiveActivityCoverStore.fileName(for: id), containerURL: container))
        let pixels = try #require(saved.cgImage)
        // Full-quality shared covers are stored up to 960 px; the Widget decoder
        // downsamples each presentation independently to its actual view size.
        #expect(pixels.width <= 960)
        #expect(pixels.height <= 960)
    }

    @Test @MainActor func intentWaitsForStatePublication() async throws {
        let router = ReaderLiveActivityCommandRouter.shared
        let bookID = UUID().uuidString
        var command: ReaderLiveActivityCommand?
        var published = false
        router.register(bookID: bookID, synchronize: {
            await Task.yield()
            published = true
        }) { command = $0 }
        router.markReady(bookID: bookID)
        defer { router.unregister(bookID: bookID) }

        _ = try await ReaderSetPlaybackIntent(bookID: bookID, desiredIsPlaying: false).perform()
        #expect(command == .playbackPause)
        #expect(published)
        published = false
        _ = try await ReaderSetPlaybackIntent(bookID: bookID, desiredIsPlaying: true).perform()
        #expect(command == .playbackPlay)
        #expect(published)
    }

    @Test @MainActor func unavailableReaderDoesNotAcknowledgeQueuedPlayback() async {
        let router = ReaderLiveActivityCommandRouter.shared
        // There is no registered view/handler for this random book ID.
        let bookID = UUID().uuidString
        let handled = await router.sendAndWait(.playbackPause, bookID: bookID)
        #expect(!handled)
    }

    @Test @MainActor func nativeMediaPausePublishesBeforeMetadataRefresh() {
        let manager = ReaderNowPlayingManager.shared
        let bookID = UUID().uuidString
        manager.update(bookID: bookID, title: "测试书籍", chapter: "第一章",
                       isPlaying: true, progress: 0.2, currentPage: 1,
                       totalPages: 100, cover: nil, coverKey: "cover-A")
        manager.publishPlaybackState(bookID: bookID, isPlaying: false)
        let rate = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double
        #expect(rate == 0)
        manager.clear(bookID: bookID)
    }

    @Test @MainActor func sharedPlaybackPublishesPauseAndStopWithoutReaderView() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = BookStore(directory: directory)
        let id = UUID()
        store.playbackBookID = id
        let manager = ReaderNowPlayingManager.shared
        defer {
            store.playbackSpeech.stop()
            manager.clear(bookID: id.uuidString)
            try? FileManager.default.removeItem(at: directory)
        }
        manager.update(bookID: id.uuidString, title: "同步测试", chapter: "第一章",
                       isPlaying: true, progress: 0, currentPage: 1, totalPages: 1,
                       cover: nil, coverKey: id.uuidString)
        store.playbackSpeech.toggle(chunks: ["无需网络的暂停会话"], rate: 1,
                                    voiceID: "test", startPaused: true)
        // No queue yield and no ReaderView observer: BookStore must publish inline.
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
        manager.publishPlaybackState(bookID: id.uuidString, isPlaying: true)
        store.playbackSpeech.stop()
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
    }

    @Test @MainActor func playbackStatePublishesWithoutAView() async {
        let speech = SpeechManager()
        var receivedPausedState = false
        speech.onPlaybackStateChange = {
            receivedPausedState = speech.isActive && speech.isPaused
        }
        speech.toggle(chunks: ["测试后台状态"], rate: 1, voiceID: "test", startPaused: true)
        // Delivery is coalesced on the main queue after all state properties settle.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(receivedPausedState)
        speech.onPlaybackStateChange = nil
        speech.stop()
    }

    @Test @MainActor func compactCoverUsesItsOwnPixelBudget() throws {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: container) }
        let name = ReaderLiveActivityCoverStore.fileName(for: "thumbnail-cover")
        #expect(ReaderLiveActivityCoverStore.save(image: nil, title: "封面", bookID: "thumbnail-cover", containerURL: container))
        let large = try #require(ReaderLiveActivityCoverStore.loadImage(fileName: name, size: CGSize(width: 40, height: 54), containerURL: container))
        let compact = try #require(ReaderLiveActivityCoverStore.loadImage(fileName: name, size: CGSize(width: 18, height: 22), containerURL: container))
        #expect(try #require(compact.cgImage).height <= 66)
        #expect(compact.size.height <= 22)
        #expect(large.size.height <= 54)
        #expect(try #require(large.cgImage).height > #require(compact.cgImage).height)
    }

    @Test @MainActor func successiveTapsUseLiveStateEvenWhenTheSnapshotIsStale() async throws {
        let router = ReaderLiveActivityCommandRouter.shared
        let bookID = UUID().uuidString
        var playing = true
        var published: [Bool] = []
        router.register(bookID: bookID, synchronize: {
            published.append(playing)
        }) { command in
            if command == .togglePlayback { playing.toggle() }
        }
        router.markReady(bookID: bookID)
        defer { router.unregister(bookID: bookID) }
        // Both executions come from the very same rendered control instance.
        let intent = ReaderTogglePlaybackIntent(bookID: bookID)
        _ = try await intent.perform()
        #expect(!playing)
        _ = try await intent.perform()
        #expect(playing)
        #expect(published == [false, true])
    }

    @Test @MainActor func systemArtworkRemainsIdenticalAcrossThemeAndPause() throws {
        let manager = ReaderNowPlayingManager.shared
        let id = UUID().uuidString
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 320)).image { ctx in
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 320))
        }
        defer { manager.clear(bookID: id) }
        manager.update(bookID: id, title: "书籍", chapter: "一", isPlaying: true,
                       progress: 0, currentPage: 1, totalPages: 10,
                       cover: cover, coverKey: id, isDark: true)
        let original = try #require(MPNowPlayingInfoCenter.default()
            .nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        manager.update(bookID: id, title: "书籍", chapter: "一", isPlaying: false,
                       progress: 0, currentPage: 1, totalPages: 10,
                       cover: cover, coverKey: id, isDark: false)
        let after = try #require(MPNowPlayingInfoCenter.default()
            .nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        #expect(original === after)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
    }

    @Test @MainActor func onlyOneLockScreenPlaybackSurfaceIsAllowed() {
        #expect(ReaderPlaybackSurfacePolicy.surface == .systemNowPlaying)
    }

    @Test func chapterProgressUsesChapterRangeNotBookRange() {
        #expect(ReaderChapterProgress.fraction(position: 250, start: 200, end: 400) == 0.25)
        #expect(ReaderChapterProgress.fraction(position: 400, start: 400, end: 800) == 0)
        #expect(ReaderChapterProgress.fraction(position: 900, start: 400, end: 800) == 1)
        #expect(ReaderChapterProgress.fraction(position: 12, start: 30, end: 30) == 0)
        #expect(ReaderChapterProgress.fraction(position: -1, start: 0, end: 100) == 0)
    }

    @Test func appearanceDoesNotDependOnPlaybackState() {
        #expect(ReaderPlaybackAppearance.resolve(preference: "light", systemIsDark: true) == .light)
        #expect(ReaderPlaybackAppearance.resolve(preference: "dark", systemIsDark: false) == .dark)
        #expect(ReaderPlaybackAppearance.resolve(preference: "system", systemIsDark: true) == .dark)
        #expect(ReaderPlaybackAppearance.resolve(preference: "system", systemIsDark: false) == .light)

        // Playback changes must not mutate the chosen appearance in ActivityKit state.
        let playing = ReaderActivityAttributes.ContentState(
            chapterTitle: "测试", isPlaying: true, progress: 0.2, isDark: false)
        let paused = ReaderActivityAttributes.ContentState(
            chapterTitle: "测试", isPlaying: false, progress: 0.2, isDark: false)
        #expect(!playing.isDark && !paused.isDark)
        #expect(playing.isPlaying && !paused.isPlaying)
    }

    @Test @MainActor func systemMediaStateFollowsPlaybackAndBookLifecycle() throws {
        let manager = ReaderNowPlayingManager.shared
        let id = UUID().uuidString
        defer { manager.clear(bookID: id) }
        func publish(_ playing: Bool) {
            manager.update(bookID: id, title: "测试书籍", chapter: "第一章", isPlaying: playing,
                progress: 0.25, currentPage: 25, totalPages: 100, cover: nil, coverKey: id)
        }
        publish(true)
        var info = try #require(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        #expect(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1)
        #expect(info[MPMediaItemPropertyTitle] as? String == "测试书籍")
        #expect(info[MPMediaItemPropertyAlbumTitle] == nil)
        #expect(info[MPNowPlayingInfoPropertyPlaybackProgress] == nil)
        publish(false)
        info = try #require(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        #expect(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
        // A theme switch while paused keeps the playback state paused.
        manager.update(bookID: id, title: "测试书籍", chapter: "第一章", isPlaying: false,
            progress: 0.25, currentPage: 25, totalPages: 100,
            cover: nil, coverKey: id, isDark: false)
        info = try #require(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        #expect(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
        manager.clear(bookID: "another-book")
        #expect(manager.bookID == id)
        publish(true)
        info = try #require(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        #expect(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1)
        manager.clear(bookID: id)
        #expect(manager.bookID == nil)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo == nil)
    }

    @Test @MainActor func continuousViewportUsesScrolledCoordinates() async throws {
        let text = (0..<250).map { "第\($0)行：翻页切换应保留阅读位置，不得退回开头。\n" }.joined()
        let parent = ReaderContinuousTextView(bookID: UUID(), sourceRevision: UUID(),
            text: text, fontSize: 21, isDark: false, publisherLayout: false,
            headings: [], styles: [], horizontalInset: 16, initialOffset: 0,
            jumpID: nil, jumpOffset: nil, searchMatch: nil, highlightedParagraph: nil,
            onSingleTap: {}, onDoubleTap: { _ in }, onVisiblePosition: { _ in },
            onUserScrollPosition: { _ in }, onUserScrollActivity: { _ in })
        let coordinator = parent.makeCoordinator()
        let view = UITextView(usingTextLayoutManager: true)
        view.frame = CGRect(x: 0, y: 0, width: 350, height: 600)
        view.textContainerInset = UIEdgeInsets(top: 10, left: 16, bottom: 53, right: 16)
        coordinator.attach(view)
        coordinator.prepare(key: UUID().uuidString, initialOffset: 0)
        for _ in 0..<100 {
            if view.attributedText.length > 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(view.attributedText.length > 0)
        view.layoutIfNeeded()
        view.setContentOffset(CGPoint(x: 0, y: 1200), animated: false)
        view.layoutIfNeeded()
        let point = CGPoint(x: view.bounds.minX + view.textContainerInset.left + view.textContainer.lineFragmentPadding + parent.fontSize * 2 + 1,
                            y: view.bounds.minY + view.textContainerInset.top + parent.fontSize / 2)
        let position = try #require(view.closestPosition(to: point))
        let line = view.tokenizer.rangeEnclosingPosition(position, with: .line,
            inDirection: UITextDirection(rawValue: UITextStorageDirection.forward.rawValue))
        let expected = view.offset(from: view.beginningOfDocument, to: line?.start ?? position)
        #expect(expected > 100)
        #expect(coordinator.currentOffset() == expected)
        coordinator.moveViewport(1)
        #expect(view.contentOffset.y > 1200)
        #expect((coordinator.currentOffset() ?? 0) > expected)
        coordinator.moveViewport(-1)
        #expect(abs(view.contentOffset.y - 1200) < 2)
        view.setContentOffset(.zero, animated: false)
        coordinator.moveViewport(-1)
        #expect(view.contentOffset.y >= -view.adjustedContentInset.top)
    }

    @Test @MainActor func continuousEffectRestoresRequestedVisiblePosition() async throws {
        let text = (0..<300).map { "第\($0)行：切换后应该看见同一段内容。\n" }.joined()
        var reported: Int?
        let target = 2400
        let parent = ReaderContinuousTextView(bookID: UUID(), sourceRevision: UUID(),
            text: text, fontSize: 21, isDark: false, publisherLayout: false,
            headings: [], styles: [], horizontalInset: 16, initialOffset: target,
            jumpID: nil, jumpOffset: nil, searchMatch: nil, highlightedParagraph: nil,
            onSingleTap: {}, onDoubleTap: { _ in }, onVisiblePosition: { reported = $0 },
            onUserScrollPosition: { _ in }, onUserScrollActivity: { _ in })
        let coordinator = parent.makeCoordinator()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 350, height: 600))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let view = UITextView(usingTextLayoutManager: true)
        view.frame = host.view.bounds
        view.textContainerInset = UIEdgeInsets(top: 10, left: 16, bottom: 53, right: 16)
        host.view.addSubview(view)
        coordinator.attach(view)
        coordinator.prepare(key: UUID().uuidString, initialOffset: target)
        for _ in 0..<120 {
            if reported != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reported != nil, "目标位置必须经可见布局确认后发布")
        #expect(abs((coordinator.currentOffset() ?? 0) - target) < 80)

        // Repeated recreation/reflow must not walk backward one line per switch.
        let firstVisible = try #require(coordinator.currentOffset())
        for _ in 0..<6 {
            reported = nil
            coordinator.prepare(key: UUID().uuidString, initialOffset: firstVisible)
            for _ in 0..<100 {
                if reported != nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        #expect(coordinator.currentOffset() == firstVisible)

        // Scroll to the preceding edge of a bounded text window. Recentering
        // must preserve the visible paragraph instead of jumping by a window.
        coordinator.scrollViewWillBeginDragging(view)
        view.setContentOffset(CGPoint(x: 0, y: 120), animated: false)
        view.layoutIfNeeded()
        let beforeRecenter = try #require(coordinator.currentOffset())
        reported = nil
        coordinator.scrollViewDidEndDragging(view, willDecelerate: false)
        for _ in 0..<60 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(abs((coordinator.currentOffset() ?? 0) - beforeRecenter) < 80)
        #expect(reported != nil)

        // A late scroll publication must not survive switching the effect.
        reported = nil
        coordinator.scrollViewWillBeginDragging(view)
        view.setContentOffset(CGPoint(x: 0, y: 600), animated: false)
        coordinator.scrollViewDidEndDragging(view, willDecelerate: false)
        ReaderContinuousTextView.dismantleUIView(view, coordinator: coordinator)
        try await Task.sleep(for: .milliseconds(100))
        #expect(reported == nil)
        #expect(coordinator.currentOffset() == nil)
    }

    @Test @MainActor func retiredSlidingPagerCannotChangeReadingPosition() throws {
        var selected = 0
        let pages = (0..<3).map {
            ReadingPage(attributedText: NSAttributedString(string: "页\($0)"),
                        plainText: "页\($0)", offset: $0 * 100, renderHeight: 200)
        }
        let parent = ReaderSlidingPager(pages: pages,
            selection: Binding(get: { selected }, set: { selected = $0 }),
            generation: UUID(), highlightedParagraph: nil, darkHighlight: false,
            searchMatchRange: nil, onSingleTap: {}, onDoubleTap: { _ in })
        let coordinator = parent.makeCoordinator()
        let pager = UIPageViewController(transitionStyle: .scroll,
                                        navigationOrientation: .horizontal)
        let page = try #require(coordinator.pageController(at: 1))
        pager.setViewControllers([page], direction: .forward, animated: false)
        ReaderSlidingPager.dismantleUIViewController(pager, coordinator: coordinator)
        coordinator.pageViewController(pager, didFinishAnimating: true,
                                       previousViewControllers: [], transitionCompleted: true)
        #expect(selected == 0, "切换效果后旧分页器不能回写页码")
    }

}
