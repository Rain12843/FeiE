import MediaPlayer
import UIKit

/// SpringBoard owns the waveform, artwork expansion and media transport UI.
/// Use the same media session on Simulator and physical devices. A custom Live
/// Activity cannot suppress the audio session's system presentation reliably.
enum ReaderPlaybackSurfacePolicy {
    enum Surface { case systemNowPlaying }
    static let surface: Surface = .systemNowPlaying
}

/// One system media session for Lock Screen, Control Center and Dynamic Island.
/// Remote controls route through the same handler as the reader's own controls.
@MainActor
final class ReaderNowPlayingManager {
    static let shared = ReaderNowPlayingManager()
    private let center = MPNowPlayingInfoCenter.default()
    private let commands = MPRemoteCommandCenter.shared()
    private var targets: [(MPRemoteCommand, Any)] = []
    private(set) var bookID: String?
    private var artworkKey: String?
    private var artwork: MPMediaItemArtwork?

    // Publishing an identical nowPlayingInfo dictionary during every page/progress tick
    // can cause the system player to redraw or flash while Play/Pause is changing.
    private struct PublishedState: Equatable {
        var bookID: String
        var title: String
        var chapter: String
        var isPlaying: Bool
        var coverKey: String
        var hasArtwork: Bool
    }
    private var lastPublishedState: PublishedState?

    private init() {}

    func update(bookID: String, title: String, chapter: String, isPlaying: Bool,
                progress: Double, currentPage: Int, totalPages: Int,
                cover: UIImage?, coverKey: String, isDark: Bool = true,
                forcePublish: Bool = false) {
        _ = isDark  // API compatibility; artwork and player metadata are theme-neutral.
        if self.bookID != bookID {
            self.bookID = bookID
            artworkKey = nil
            artwork = nil
            lastPublishedState = nil
            installCommands()
            UIApplication.shared.beginReceivingRemoteControlEvents()
        }
        // The artwork uses a fixed light-gray matte, never the Reader theme.
        // Theme or Play/Pause changes must not regenerate the artwork.
        let artworkChanged = artworkKey != coverKey || (artwork == nil && cover != nil)
        if artworkChanged {
            artworkKey = coverKey
            artwork = cover.map { makeSystemArtwork(from: $0) }
        }
        let published = PublishedState(
            bookID: bookID, title: title, chapter: chapter,
            isPlaying: isPlaying, coverKey: coverKey,
            hasArtwork: artwork != nil
        )
        guard published != lastPublishedState || artworkChanged || forcePublish else { return }
        lastPublishedState = published
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: chapter,
            MPNowPlayingInfoPropertyExternalContentIdentifier: bookID,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        // Azure narration has no fixed duration. Avoid fake timeline, page-count and
        // percentage metadata in iOS' system-owned Lock Screen / Control Center UI.
        center.nowPlayingInfo = info
    }

    /// Update the system-owned media transport state before rebuilding artwork,
    /// chapter information or ActivityKit content. Called synchronously after an
    /// accepted remote transport command on the main actor.
    /// This does not override iOS authentication rules for Live Activity buttons.
    func publishPlaybackState(bookID: String, isPlaying: Bool) {
        guard self.bookID == bookID else { return }
        let rate = isPlaying ? 1.0 : 0.0
        // Keep the metadata cache coherent with the quick transport update, so a
        // subsequent identical snapshot will not unnecessarily re-render artwork.
        if var cached = lastPublishedState {
            cached.isPlaying = isPlaying
            lastPublishedState = cached
        }
        // Reassign metadata when the rate changes. On iOS the actual audio engine
        // must also pause: playbackState is only authoritative on macOS.
        if var current = center.nowPlayingInfo,
           (current[MPNowPlayingInfoPropertyPlaybackRate] as? Double) != rate {
            current[MPNowPlayingInfoPropertyPlaybackRate] = rate
            center.nowPlayingInfo = current
        }
    }

    /// Present the entire portrait book cover within a 1:1 Now Playing artwork.
    /// On a supported iOS lock screen, *iOS* controls the expand / collapse
    /// gesture and animation when the user taps the system artwork thumbnail.
    /// An app cannot programmatically open a floating overlay above Now Playing.
    private func makeSystemArtwork(from image: UIImage) -> MPMediaItemArtwork {
        // Provide high-resolution square metadata. The complete portrait cover
        // remains visible on the light-gray matte; iOS handles artwork tapping
        // and expansion in its *native* media player, not in Live Activity UI.
        let edge: CGFloat = 960
        let inset: CGFloat = 10
        let background = UIColor(red: 0.915, green: 0.922, blue: 0.935, alpha: 1)
        let renderFormat = UIGraphicsImageRendererFormat()
        renderFormat.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: edge, height: edge),
                                               format: renderFormat)
        let fitted = renderer.image { _ in
            background.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: edge, height: edge))
            let width = max(1, image.size.width)
            let height = max(1, image.size.height)
            let scale = min((edge - inset * 2) / width, (edge - inset * 2) / height)
            let targetWidth = width * scale
            let targetHeight = height * scale
            let frame = CGRect(x: (edge - targetWidth) / 2,
                               y: (edge - targetHeight) / 2,
                               width: targetWidth, height: targetHeight)
            image.draw(in: frame)
        }
        return MPMediaItemArtwork(boundsSize: fitted.size) { _ in fitted }
    }

    func clear(bookID: String) {
        guard self.bookID == bookID else { return }
        self.bookID = nil
        center.nowPlayingInfo = nil
        artwork = nil
        artworkKey = nil
        lastPublishedState = nil
        removeCommands()
        UIApplication.shared.endReceivingRemoteControlEvents()
    }

    private func installCommands() {
        removeCommands()
        register(commands.playCommand, action: .playbackPlay)
        register(commands.pauseCommand, action: .playbackPause)
        register(commands.togglePlayPauseCommand, action: .togglePlayback)
        register(commands.previousTrackCommand, action: .previousChapter)
        register(commands.nextTrackCommand, action: .nextChapter)
        commands.changePlaybackPositionCommand.isEnabled = false
        commands.skipForwardCommand.isEnabled = false
        commands.skipBackwardCommand.isEnabled = false
    }

    private func register(_ command: MPRemoteCommand, action: ReaderLiveActivityCommand) {
        command.isEnabled = true
        let requestedBookID = bookID
        let target = command.addTarget { [weak self] _ in
            // Remote callbacks may run on a private MediaPlayer queue. Do not return
            // success before dispatching the command: when locking the phone, iOS
            // may suspend the app before an un-awaited Task gets to update the state.
            var accepted = false
            let performOnMain = { @MainActor in
                guard let self, let requestedBookID,
                      self.bookID == requestedBookID else { return }
                // Keep publication alive when pausing removes active background audio.
                let application = UIApplication.shared
                var backgroundTask = UIBackgroundTaskIdentifier.invalid
                backgroundTask = application.beginBackgroundTask(withName: "Reader media command") {
                    if backgroundTask != .invalid {
                        application.endBackgroundTask(backgroundTask)
                        backgroundTask = .invalid
                    }
                }
                accepted = ReaderLiveActivityCommandRouter.shared.executeIfReady(
                    action, bookID: requestedBookID)
                DispatchQueue.main.async {
                    if backgroundTask != .invalid {
                        application.endBackgroundTask(backgroundTask)
                        backgroundTask = .invalid
                    }
                }
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(performOnMain)
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated(performOnMain)
                }
            }
            return accepted ? .success : .noSuchContent
        }
        targets.append((command, target))
    }

    private func removeCommands() {
        for (command, target) in targets {
            command.removeTarget(target)
            command.isEnabled = false
        }
        targets.removeAll()
    }
}
