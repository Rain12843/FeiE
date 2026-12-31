import ActivityKit
import AppIntents
import SwiftUI
import UIKit
import WidgetKit

// Unified, theme-independent light-gray identity for Reader's custom player.
// Dynamic Island is system-black; only its foreground can be styled.
private enum ReaderComponentStyle {
    static let background = Color(red: 0.915, green: 0.922, blue: 0.935)
    static let primary = Color(red: 0.13, green: 0.15, blue: 0.19)
    static let islandPrimary = Color(red: 0.84, green: 0.86, blue: 0.89)
    static let islandSecondary = Color(red: 0.67, green: 0.70, blue: 0.75)
    static let separator = Color(red: 0.58, green: 0.61, blue: 0.65)

    static func foreground(inIsland: Bool) -> Color {
        inIsland ? islandPrimary : primary
    }

    static func secondary(inIsland: Bool) -> Color {
        inIsland ? islandSecondary : primary.opacity(0.67)
    }
}
@available(iOS 16.1, *)
struct ReaderLiveActivityWidgetLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ReaderActivityAttributes.self) { context in
            ReaderLockScreenActivityView(context: context)
                .environment(\.colorScheme, .light)
                .activityBackgroundTint(ReaderComponentStyle.background)
                .activitySystemActionForegroundColor(ReaderComponentStyle.primary)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    ReaderPlaybackCard(
                        title: context.attributes.bookTitle,
                        chapter: context.state.chapterTitle,
                        coverFileName: context.attributes.coverImageFileName,
                        coverRevision: context.state.coverRevision,
                        bookID: context.attributes.bookID,
                        isPlaying: context.state.isPlaying,
                        isBuffering: context.state.isBuffering,
                        progress: context.state.progress,
                        isCompact: true,
                        isInIsland: true
                    )
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)
                }
            } compactLeading: {
                ReaderActivityCoverView(fileName: context.attributes.coverImageFileName)
                    .id(context.state.coverRevision)
                    .frame(width: 19, height: 23)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } compactTrailing: {
                ReaderPlaybackWaveform(isPlaying: context.state.isPlaying,
                                       isBuffering: context.state.isBuffering,
                                       iconSize: 17,
                                       isInIsland: true)
            } minimal: {
                ReaderPlaybackWaveform(isPlaying: context.state.isPlaying,
                                       isBuffering: context.state.isBuffering,
                                       iconSize: 16,
                                       isInIsland: true)
            }
            .keylineTint(ReaderComponentStyle.islandSecondary)
        }
    }
}

/// Both presentations share one view hierarchy, spacing system and controls.
/// No redundant "正在朗读", page count or percentage is rendered.
private struct ReaderPlaybackCard: View {
    let title: String
    let chapter: String
    let coverFileName: String?
    let coverRevision: String?
    let bookID: String
    let isPlaying: Bool
    let isBuffering: Bool
    let progress: Double
    let isCompact: Bool
    let isInIsland: Bool

    private var foreground: Color {
        ReaderComponentStyle.foreground(inIsland: isInIsland)
    }

    var body: some View {
        VStack(spacing: isCompact ? 10 : 12) {
            HStack(alignment: .center, spacing: 12) {
                ReaderActivityCoverView(fileName: coverFileName)
                    .id(coverRevision)
                    .frame(width: isCompact ? 40 : 48, height: isCompact ? 54 : 64)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityLabel("当前书籍封面")

                VStack(alignment: .leading, spacing: 5) {
                    Text(title)
                        .font(.system(size: isCompact ? 16 : 17, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(chapter)
                        .font(.system(size: isCompact ? 12 : 13))
                        .foregroundStyle(ReaderComponentStyle.secondary(inIsland: isInIsland))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Similar to iOS' playback glyph. Animates while playing where the
                // host allows symbol effects; pause/buffering stays still.
                ReaderPlaybackWaveform(isPlaying: isPlaying,
                                       isBuffering: isBuffering,
                                       iconSize: isCompact ? 20 : 23,
                                       isInIsland: isInIsland)
                    .frame(width: 28, height: 32)
                    .accessibilityLabel(isBuffering ? "语音缓冲中" : (isPlaying ? "正在播放" : "已暂停"))
            }

            ReaderChapterProgressBar(progress: progress, isCompact: isCompact,
                                     isInIsland: isInIsland)

            ReaderActivityTransportControls(bookID: bookID,
                                            isPlaying: isPlaying,
                                            isCompact: isCompact,
                                            foregroundColor: foreground)
        }
        .foregroundStyle(foreground)
    }
}

/// Short 6pt capsule bar; its fill represents the *current chapter* (0...1).
/// Do not animate fake time during playback: the host updates on audio word boundaries.
private struct ReaderChapterProgressBar: View {
    let progress: Double
    let isCompact: Bool
    let isInIsland: Bool

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(ReaderComponentStyle.separator.opacity(isInIsland ? 0.35 : 0.33))
                Capsule()
                    .fill(isInIsland ? ReaderComponentStyle.islandPrimary : ReaderComponentStyle.primary)
                    .frame(width: max(0, geometry.size.width * min(max(progress, 0), 1)))
            }
        }
        .frame(height: isCompact ? 5 : 6)
        .frame(maxWidth: isCompact ? 225 : 265)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("当前章节朗读进度")
        .accessibilityValue("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
    }
}

private struct ReaderLockScreenActivityView: View {
    let context: ActivityViewContext<ReaderActivityAttributes>

    var body: some View {
        ReaderPlaybackCard(
            title: context.attributes.bookTitle,
            chapter: context.state.chapterTitle,
            coverFileName: context.attributes.coverImageFileName,
            coverRevision: context.state.coverRevision,
            bookID: context.attributes.bookID,
            isPlaying: context.state.isPlaying,
            isBuffering: context.state.isBuffering,
            progress: context.state.progress,
            isCompact: false,
            isInIsland: false
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
}

/// Five independent round bars, phased like the Apple playback level meter.
/// WidgetKit can throttle or stop continuous animation, especially on Always-On
/// displays. This is a best-effort visual; it does not analyze audio PCM levels.
private struct ReaderPlaybackWaveform: View {
    let isPlaying: Bool
    let isBuffering: Bool
    let iconSize: CGFloat
    let isInIsland: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    private var color: Color {
        ReaderComponentStyle.foreground(inIsland: isInIsland)
    }

    @ViewBuilder
    var body: some View {
        if isBuffering {
            Image(systemName: "ellipsis")
                .font(.system(size: iconSize * 0.9, weight: .semibold))
                .foregroundStyle(color.opacity(0.65))
        } else if isPlaying && !reduceMotion && !isLuminanceReduced {
            if #available(iOS 17.0, *) {
                PhaseAnimator([0, 1, 2, 3, 4, 5, 6, 7]) { phase in
                    ReaderWaveformBars(phase: phase, iconSize: iconSize, color: color)
                } animation: { _ in
                    .easeInOut(duration: 0.24)
                }
            } else {
                // Earlier Live Activity hosts do not support PhaseAnimator.
                Image(systemName: "waveform")
                    .font(.system(size: iconSize, weight: .medium))
                    .foregroundStyle(color)
                    .symbolEffect(.variableColor, options: .repeating,
                                  isActive: true)
            }
        } else {
            ReaderWaveformBars(phase: 0, iconSize: iconSize,
                               color: color.opacity(isPlaying ? 0.8 : 0.46))
        }
    }
}

private struct ReaderWaveformBars: View {
    let phase: Int
    let iconSize: CGFloat
    let color: Color

    // Asymmetric patterns avoid five bars moving identically. Deterministic
    // phases keep the widget small and avoid timer/AVAudio dependencies.
    private static let levels: [[CGFloat]] = [
        [0.28, 0.65, 0.96, 0.56, 0.36],
        [0.69, 0.34, 0.77, 0.32, 0.86],
        [0.36, 0.95, 0.42, 0.81, 0.33],
        [0.82, 0.48, 0.90, 0.38, 0.57],
        [0.47, 0.80, 0.31, 0.97, 0.42],
        [0.94, 0.41, 0.72, 0.46, 0.82],
        [0.30, 0.88, 0.98, 0.56, 0.25],
        [0.66, 0.33, 0.61, 0.90, 0.51]
    ]

    var body: some View {
        HStack(alignment: .center, spacing: iconSize > 20 ? 2.4 : 1.7) {
            ForEach(0..<5, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(color)
                    .frame(width: max(2, iconSize * 0.12),
                           height: max(3, Self.levels[phase % Self.levels.count][index] * iconSize))
            }
        }
        .frame(height: iconSize)
        .accessibilityHidden(true)
    }
}

private struct ReaderActivityTransportControls: View {
    let bookID: String
    let isPlaying: Bool
    let isCompact: Bool
    let foregroundColor: Color

    private var smallIconSize: CGFloat { isCompact ? 19 : 22 }
    private var centralIconSize: CGFloat { isCompact ? 22 : 26 }
    private var controlHeight: CGFloat { isCompact ? 35 : 40 }

    var body: some View {
        HStack(spacing: 0) {
            if #available(iOS 17.0, *) {
                Button(intent: ReaderPreviousChapterIntent(bookID: bookID)) {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: smallIconSize, weight: .medium))
                        .frame(maxWidth: .infinity, minHeight: controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("上一章")
            } else {
                disabledControl("backward.end.fill", label: "上一章")
            }

            if #available(iOS 17.0, *) {
                // Send the *target state*, not a blind toggle. Repeated touches on a
                // stale lock-screen snapshot cannot flip playback twice by mistake.
                Button(intent: ReaderTogglePlaybackIntent(bookID: bookID)) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: centralIconSize, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPlaying ? "暂停朗读" : "继续朗读")
            } else {
                disabledControl(isPlaying ? "pause.fill" : "play.fill", label: "播放或暂停")
            }

            if #available(iOS 17.0, *) {
                Button(intent: ReaderNextChapterIntent(bookID: bookID)) {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: smallIconSize, weight: .medium))
                        .frame(maxWidth: .infinity, minHeight: controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("下一章")
            } else {
                disabledControl("forward.end.fill", label: "下一章")
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func disabledControl(_ symbol: String, label: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: smallIconSize, weight: .medium))
            .foregroundStyle(foregroundColor.opacity(0.3))
            .frame(maxWidth: .infinity, minHeight: controlHeight)
            .accessibilityLabel("\(label)，需要 iOS 17 或更高版本")
    }
}

private struct ReaderActivityCoverView: View {
    let fileName: String?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                ReaderComponentStyle.background
                if let image = ReaderLiveActivityCoverStore.loadImage(fileName: fileName,
                                                                       size: geometry.size) {
                    Image(uiImage: image)
                        .renderingMode(.original)
                        .resizable()
                        .scaledToFit() // Keep the entire book cover visible.
                        .frame(width: geometry.size.width, height: geometry.size.height)
                } else {
                    Image(systemName: "book.closed.fill")
                        .font(.title3)
                        .foregroundStyle(ReaderComponentStyle.primary.opacity(0.85))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
    }
}

