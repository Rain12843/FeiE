import ActivityKit
import Foundation

/// The sole mapping from Reader's persisted theme preference to an explicit appearance.
/// Playback changes must never participate in theme resolution.
enum ReaderPlaybackAppearance: String, Codable, Equatable {
    case light
    case dark

    static func resolve(preference: String, systemIsDark: Bool) -> Self {
        switch preference {
        case "light": return .light
        case "dark": return .dark
        default: return systemIsDark ? .dark : .light
        }
    }

    var isDark: Bool { self == .dark }
}

/// Chapter-local fraction, derived from the last confirmed audible text position.
/// end is exclusive; an invalid range is treated as empty instead of dividing by zero.
enum ReaderChapterProgress {
    static func fraction(position: Int, start: Int, end: Int) -> Double {
        guard end > start else { return 0 }
        let clamped = min(max(position, start), end)
        return Double(clamped - start) / Double(end - start)
    }
}

@available(iOS 16.1, *)
struct ReaderActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var chapterTitle: String
        /// Represents the intended playback state, including while Azure is buffering.
        var isPlaying: Bool
        var progress: Double
        var currentPage: Int?
        var totalPages: Int?
        var isBuffering: Bool
        var coverRevision: String?
        /// Reader theme resolved to a concrete appearance for Widget Extension.
        var isDark: Bool

        init(
            chapterTitle: String,
            isPlaying: Bool,
            progress: Double,
            currentPage: Int? = nil,
            totalPages: Int? = nil,
            isBuffering: Bool = false,
            coverRevision: String? = nil,
            isDark: Bool = true
        ) {
            self.chapterTitle = chapterTitle
            self.isPlaying = isPlaying
            self.progress = min(max(progress, 0), 1)
            self.currentPage = currentPage
            self.totalPages = totalPages
            self.isBuffering = isBuffering
            self.coverRevision = coverRevision
            self.isDark = isDark
        }

        private enum CodingKeys: String, CodingKey {
            case chapterTitle, isPlaying, progress, currentPage, totalPages, isBuffering, coverRevision, isDark
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            chapterTitle = try container.decode(String.self, forKey: .chapterTitle)
            isPlaying = try container.decode(Bool.self, forKey: .isPlaying)
            progress = min(max(try container.decode(Double.self, forKey: .progress), 0), 1)
            currentPage = try container.decodeIfPresent(Int.self, forKey: .currentPage)
            totalPages = try container.decodeIfPresent(Int.self, forKey: .totalPages)
            isBuffering = try container.decodeIfPresent(Bool.self, forKey: .isBuffering) ?? false
            coverRevision = try container.decodeIfPresent(String.self, forKey: .coverRevision)
            isDark = try container.decodeIfPresent(Bool.self, forKey: .isDark) ?? true
        }
    }

    /// Stable identifier used to route Live Activity controls to the open ReaderView.
    var bookID: String
    var bookTitle: String
    /// File name inside the shared App Group container, not the app's Documents folder.
    var coverImageFileName: String?

    init(bookTitle: String, coverImageFileName: String? = nil, bookID: String = "") {
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.coverImageFileName = coverImageFileName
    }

    private enum CodingKeys: String, CodingKey {
        case bookID, bookTitle, coverImageFileName
    }

    /// Decoding defaults keep an already-running activity from an older build readable.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookID = try container.decodeIfPresent(String.self, forKey: .bookID) ?? ""
        bookTitle = try container.decode(String.self, forKey: .bookTitle)
        coverImageFileName = try container.decodeIfPresent(String.self, forKey: .coverImageFileName)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bookID, forKey: .bookID)
        try container.encode(bookTitle, forKey: .bookTitle)
        try container.encodeIfPresent(coverImageFileName, forKey: .coverImageFileName)
    }
}

