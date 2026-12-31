import Foundation
import UIKit
import Combine

/// Owns media publication and asynchronous artwork independently of SwiftUI state.
@MainActor final class ReaderMediaCoordinator: ObservableObject {
    struct Snapshot {
        let bookID: String
        let title: String
        let author: String?
        let chapter: String
        let progress: Double
        let currentPage: Int
        let totalPages: Int
        let playing: Bool
        let buffering: Bool
        let coverSource: String
        let isDark: Bool
    }
    typealias Publisher = (Snapshot, UIImage?, String, Bool) -> Void
    typealias CoverWriter = (Snapshot, UIImage?) async -> UIImage?
    private static let coverQueue = DispatchQueue(label: "Reader.MediaArtwork", qos: .utility)
    private let publish: Publisher
    private let clear: (String) -> Void
    private let retireLegacy: (String?) -> Void
    private let writeCover: CoverWriter
    private var latest: Snapshot?
    private var generation = UUID()
    private var coverTask: Task<Void, Never>?
    private var artwork: UIImage?
    private var artworkRevision = "pending"
    private var lastPublicationTime: TimeInterval = 0
    private var lastProgressTick = -1
    private(set) var lastCoverSourceKey: String?
    private(set) var coverReady = false
    private(set) var started = false

    init(publish: Publisher? = nil, clear: ((String) -> Void)? = nil,
         retireLegacy: ((String?) -> Void)? = nil, writeCover: CoverWriter? = nil) {
        self.publish = publish ?? { s, image, key, force in
            ReaderNowPlayingManager.shared.update(bookID: s.bookID, title: s.title, chapter: s.chapter,
                isPlaying: s.playing, progress: s.progress, currentPage: s.currentPage,
                totalPages: s.totalPages, cover: image, coverKey: key, isDark: s.isDark, forcePublish: force)
        }
        self.clear = clear ?? { ReaderNowPlayingManager.shared.clear(bookID: $0) }
        self.retireLegacy = retireLegacy ?? { ReaderLiveActivityManager.shared.end(bookID: $0) }
        self.writeCover = writeCover ?? { snapshot, image in
            await withCheckedContinuation { continuation in
                Self.coverQueue.async {
                    let saved = ReaderLiveActivityCoverStore.save(image: image, title: snapshot.title,
                        author: snapshot.author, bookID: snapshot.bookID)
                    let cover = saved ? ReaderLiveActivityCoverStore.loadImage(
                        fileName: ReaderLiveActivityCoverStore.fileName(for: snapshot.bookID)) : nil
                    continuation.resume(returning: cover)
                }
            }
        }
    }
    static func coverSource(for book: BookItem) -> String {
        book.coverFileName.map { "cover:\($0)" } ?? "fallback:\(book.title)"
    }
    func needsRefresh(playing: Bool, buffering: Bool, force: Bool) -> Bool {
        force || !started || latest?.playing != playing || latest?.buffering != buffering
            || ProcessInfo.processInfo.systemUptime - lastPublicationTime >= 0.8
    }
    func retryMissingArtwork() { if !coverReady { lastCoverSourceKey = nil } }
    func synchronize(_ snapshot: Snapshot, forceStart: Bool = false, forceUpdate: Bool = false,
                     coverProvider: () -> UIImage?) {
        if let previous = latest, previous.bookID != snapshot.bookID { end(bookID: previous.bookID) }
        let previous = latest
        latest = snapshot
        let sourceChanged = lastCoverSourceKey != snapshot.coverSource
        let shouldStart = forceStart || !started
        if sourceChanged {
            lastCoverSourceKey = snapshot.coverSource
            coverReady = false
            artwork = coverProvider()
            artworkRevision = "pending"
            generation = UUID()
            let token = generation
            let original = artwork
            coverTask?.cancel()
            let writer = writeCover
            coverTask = Task { [weak self] in
                let saved = await writer(snapshot, original)
                guard !Task.isCancelled, let self, self.generation == token,
                      self.started, self.latest?.bookID == snapshot.bookID, let saved else { return }
                self.artwork = saved
                self.artworkRevision = UUID().uuidString
                self.coverReady = true
                // Use the newest play/pause/chapter state, never the save's old snapshot.
                if let current = self.latest { self.publishSnapshot(current, force: true) }
            }
        }
        let tick = min(200, max(0, Int((snapshot.progress * 200).rounded(.down))))
        let critical = shouldStart || forceUpdate || sourceChanged
            || previous?.chapter != snapshot.chapter || previous?.playing != snapshot.playing
            || previous?.buffering != snapshot.buffering
        let due = tick != lastProgressTick && ProcessInfo.processInfo.systemUptime - lastPublicationTime >= 0.8
        guard critical || due else { return }
        if shouldStart { started = true; retireLegacy(nil) }
        publishSnapshot(snapshot, force: forceUpdate || shouldStart)
    }
    private func publishSnapshot(_ snapshot: Snapshot, force: Bool) {
        lastProgressTick = min(200, max(0, Int((snapshot.progress * 200).rounded(.down))))
        lastPublicationTime = ProcessInfo.processInfo.systemUptime
        publish(snapshot, artwork, "\(snapshot.bookID):\(snapshot.coverSource):\(artworkRevision)", force)
    }
    func end(bookID: String) {
        generation = UUID()
        coverTask?.cancel(); coverTask = nil
        latest = nil; started = false; artwork = nil; coverReady = false
        lastCoverSourceKey = nil; lastProgressTick = -1; lastPublicationTime = 0
        clear(bookID)
        retireLegacy(bookID)
    }
}
