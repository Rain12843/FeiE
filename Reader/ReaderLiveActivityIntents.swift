import AppIntents
import Foundation

@available(iOS 17.0, *)
struct ReaderSetPlaybackIntent: AudioPlaybackIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "设置朗读状态"
    static var description = IntentDescription("将当前书籍的朗读设置为播放或暂停。")

    @Parameter(title: "书籍 ID") var bookID: String
    @Parameter(title: "目标播放状态") var desiredIsPlaying: Bool

    init() {
        bookID = ""
        desiredIsPlaying = false
    }

    init(bookID: String, desiredIsPlaying: Bool) {
        self.bookID = bookID
        self.desiredIsPlaying = desiredIsPlaying
    }

    func perform() async throws -> some IntentResult {
        guard !bookID.isEmpty else { throw ReaderLiveActivityIntentError.missingBookID }
        guard await ReaderLiveActivityCommandRouter.shared.sendAndWait(
            desiredIsPlaying ? .playbackPlay : .playbackPause,
            bookID: bookID
        ) else { throw ReaderLiveActivityIntentError.readerNotReady }
        return .result()
    }
}

/// Resolve the toggle against the live player, never a potentially stale rendered snapshot.
@available(iOS 17.0, *)
struct ReaderTogglePlaybackIntent: AudioPlaybackIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "播放或暂停朗读"
    static var description = IntentDescription("切换当前书籍的 Azure 朗读状态。")

    @Parameter(title: "书籍 ID") var bookID: String

    init() { bookID = "" }
    init(bookID: String) { self.bookID = bookID }

    func perform() async throws -> some IntentResult {
        guard !bookID.isEmpty else { throw ReaderLiveActivityIntentError.missingBookID }
        guard await ReaderLiveActivityCommandRouter.shared.sendAndWait(.togglePlayback, bookID: bookID)
        else { throw ReaderLiveActivityIntentError.readerNotReady }
        return .result()
    }
}

@available(iOS 17.0, *)
struct ReaderPreviousChapterIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "上一章"
    static var description = IntentDescription("跳转到上一章并保留当前朗读的暂停状态。")

    @Parameter(title: "书籍 ID") var bookID: String

    init() { bookID = "" }
    init(bookID: String) { self.bookID = bookID }

    func perform() async throws -> some IntentResult {
        guard !bookID.isEmpty else { throw ReaderLiveActivityIntentError.missingBookID }
        guard await ReaderLiveActivityCommandRouter.shared.sendAndWait(.previousChapter, bookID: bookID)
        else { throw ReaderLiveActivityIntentError.readerNotReady }
        return .result()
    }
}

@available(iOS 17.0, *)
struct ReaderNextChapterIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "下一章"
    static var description = IntentDescription("跳转到下一章并保留当前朗读的暂停状态。")

    @Parameter(title: "书籍 ID") var bookID: String

    init() { bookID = "" }
    init(bookID: String) { self.bookID = bookID }

    func perform() async throws -> some IntentResult {
        guard !bookID.isEmpty else { throw ReaderLiveActivityIntentError.missingBookID }
        guard await ReaderLiveActivityCommandRouter.shared.sendAndWait(.nextChapter, bookID: bookID)
        else { throw ReaderLiveActivityIntentError.readerNotReady }
        return .result()
    }
}

private enum ReaderLiveActivityIntentError: LocalizedError {
    case missingBookID
    case readerNotReady

    var errorDescription: String? {
        switch self {
        case .missingBookID:
            return "当前阅读活动缺少书籍标识，请重新打开 Reader 并开始朗读。"
        case .readerNotReady:
            return "阅读器未准备好处理锁屏命令。请先解锁并恢复朗读；设备锁定时 Live Activity 按钮也可能要求身份验证。"
        }
    }
}

