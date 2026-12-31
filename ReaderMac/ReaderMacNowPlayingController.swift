import Foundation
import MediaPlayer
import AppKit

/// 在首次朗读后才连接系统媒体服务；窗口失焦或最小化不会注销会话。
@MainActor
final class ReaderMacNowPlayingController {
    static let shared = ReaderMacNowPlayingController()

    struct State: Equatable {
        let sessionID: UUID
        let title: String
        let chapter: String
        let phase: MacAzureSpeechPlayer.Phase

        var playbackState: MPNowPlayingPlaybackState {
            switch phase {
            case .playing: return .playing
            case .loading: return .interrupted
            case .paused: return .paused
            case .idle: return .stopped
            }
        }

        var info: [String: Any] {
            [MPMediaItemPropertyTitle: title,
             MPMediaItemPropertyArtist: chapter,
             MPNowPlayingInfoPropertyExternalContentIdentifier: sessionID.uuidString,
             MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
             MPNowPlayingInfoPropertyPlaybackRate: phase == .playing ? 1.0 : 0.0,
             MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0]
        }
    }

    private var lastState: State?
    private var targets: [(MPRemoteCommand, Any)] = []
    private var artwork: MPMediaItemArtwork?
    private var artworkSource: NSImage?
    private var artworkSessionID: UUID?
    private var artworkTitle = ""

    func update(sessionID: UUID?, title: String, chapter: String,
                phase: MacAzureSpeechPlayer.Phase, cover: NSImage? = nil) {
        guard let sessionID, phase != .idle else { clear(); return }
        let state = State(sessionID: sessionID, title: title, chapter: chapter, phase: phase)
        let artworkChanged = artworkSessionID != sessionID || artworkSource !== cover || artworkTitle != title
        guard lastState != state || artworkChanged else { return }
        if artworkChanged {
            artworkSessionID = sessionID
            artworkSource = cover
            artworkTitle = title
            let image = Self.makeArtworkImage(cover: cover, title: title)
            artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        if targets.isEmpty { installCommands() }
        lastState = state
        let center = MPNowPlayingInfoCenter.default()
        // 分段合成没有已知的全书音频时长，不将阅读百分比伪装为时间轴。
        var info = state.info
        info[MPMediaItemPropertyArtwork] = artwork
        center.nowPlayingInfo = info
        center.playbackState = state.playbackState
    }

    func clear() {
        guard lastState != nil else { return }
        lastState = nil
        artwork = nil
        artworkSource = nil
        artworkSessionID = nil
        artworkTitle = ""
        let center = MPNowPlayingInfoCenter.default()
        center.playbackState = .stopped
        center.nowPlayingInfo = nil
        for (command, target) in targets {
            command.removeTarget(target)
            command.isEnabled = false
        }
        targets.removeAll()
    }

    /// 系统媒体封面使用固定方形画布，完整保留原封面比例；仅切书或封面变化时绘制。
    static func makeArtworkImage(cover: NSImage?, title: String) -> NSImage {
        let size = NSSize(width: 512, height: 512)
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }
        NSColor(calibratedWhite: 0.94, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()
        if let cover, cover.size.width > 0, cover.size.height > 0 {
            let scale = min(size.width / cover.size.width, size.height / cover.size.height)
            let fitted = NSSize(width: cover.size.width * scale, height: cover.size.height * scale)
            cover.draw(in: NSRect(x: (size.width - fitted.width) / 2,
                                 y: (size.height - fitted.height) / 2,
                                 width: fitted.width, height: fitted.height))
        } else {
            NSColor(calibratedRed: 0.20, green: 0.37, blue: 0.61, alpha: 1).setFill()
            NSRect(x: 80, y: 24, width: 352, height: 464).fill()
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byTruncatingTail
            (title as NSString).draw(in: NSRect(x: 108, y: 120, width: 296, height: 260), withAttributes: [
                .font: NSFont.systemFont(ofSize: 34, weight: .semibold),
                .foregroundColor: NSColor.white, .paragraphStyle: paragraph
            ])
        }
        return image
    }

    private func installCommands() {
        let commands = MPRemoteCommandCenter.shared()
        bind(commands.playCommand, action: .play)
        bind(commands.pauseCommand, action: .pause)
        bind(commands.togglePlayPauseCommand, action: .toggle)
        bind(commands.stopCommand, action: .stop)
        commands.nextTrackCommand.isEnabled = false
        commands.previousTrackCommand.isEnabled = false
        commands.changePlaybackPositionCommand.isEnabled = false
        commands.skipForwardCommand.isEnabled = false
        commands.skipBackwardCommand.isEnabled = false
    }

    private func bind(_ command: MPRemoteCommand, action: ReaderMacPlaybackHub.RemoteAction) {
        command.isEnabled = true
        let target = command.addTarget { _ in
            // MediaPlayer 可在非主线程回调；同步取得真实会话，避免排队命令串到另一窗口。
            let perform = {
                MainActor.assumeIsolated {
                    ReaderMacPlaybackHub.shared.remoteControl(action)
                        ? MPRemoteCommandHandlerStatus.success : .noActionableNowPlayingItem
                }
            }
            return Thread.isMainThread ? perform() : DispatchQueue.main.sync(execute: perform)
        }
        targets.append((command, target))
    }
}
