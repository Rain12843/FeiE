import SwiftUI
import AppKit

// MARK: - App 菜单、快捷键与播放控制事件

extension Notification.Name {
    static let readerMacImportBooks = Notification.Name("ReaderMac.ImportBooks")
    static let readerMacToggleSpeech = Notification.Name("ReaderMac.ToggleSpeech")
    static let readerMacStopSpeech = Notification.Name("ReaderMac.StopSpeech")
    static let readerMacPlaySpeech = Notification.Name("ReaderMac.PlaySpeech")
    static let readerMacPauseSpeech = Notification.Name("ReaderMac.PauseSpeech")
    static let readerMacSpeechSettings = Notification.Name("ReaderMac.SpeechSettings")
    static let readerMacReaderCommand = Notification.Name("ReaderMac.ReaderCommand")
}

enum ReaderMacReaderCommand: String {
    case chapters
    case search, searchNext, searchPrevious
    case fontIncrease, fontDecrease, fontReset, typography
    case modeScroll, modeFade
    case previousChapter, nextChapter
    case previousPage, nextPage
    case toggleBookmark
}

/// 共享给 App 菜单与 macOS 菜单栏附加项。阅读器仍独立持有 Azure 播放器；
/// 这里仅同步轻量状态并转发事件，不读取钥匙串、不重新创建音频会话。
@MainActor
final class ReaderMacPlaybackHub: ObservableObject {
    static let shared = ReaderMacPlaybackHub()

    @Published private(set) var activeSessionID: UUID?
    @Published private(set) var focusedSessionID: UUID?
    @Published private(set) var playbackSessionID: UUID?
    @Published private(set) var bookTitle = ""
    @Published private(set) var chapterTitle = ""
    @Published private(set) var progress = 0.0
    @Published private(set) var phase: MacAzureSpeechPlayer.Phase = .idle
    @Published private(set) var voiceName = ""
    @Published private(set) var speechRate = 1.0

    private struct Snapshot {
        var title: String
        var chapter = "正在载入目录"
        var progress = 0.0
        var phase: MacAzureSpeechPlayer.Phase = .idle
        var voice = ""
        var rate = 1.0
        var cover: NSImage? = nil
    }
    private final class WindowReference { weak var window: NSWindow?; init(_ window: NSWindow) { self.window = window } }
    private var snapshots: [UUID: Snapshot] = [:]
    private var windows: [UUID: WindowReference] = [:]
    private var focusHistory: [UUID] = []
    var hasReader: Bool { activeSessionID != nil }
    var isSpeaking: Bool { phase == .playing }
    var hasPlayback: Bool { phase != .idle }
    var isLoading: Bool { phase == .loading }
    private init() {}

    func bindWindow(sessionID: UUID, window: NSWindow) { windows[sessionID] = WindowReference(window) }
    func attach(sessionID: UUID, title: String) {
        if snapshots[sessionID] == nil { snapshots[sessionID] = Snapshot(title: title) }
        focusedSessionID = sessionID
        focusHistory.removeAll { $0 == sessionID }; focusHistory.append(sessionID)
        publish()
    }
    func clearFocus() { focusedSessionID = nil; publish() }
    func update(sessionID: UUID, title: String, chapter: String, progress: Double,
                phase: MacAzureSpeechPlayer.Phase, voice: String, rate: Double, cover: NSImage? = nil) {
        snapshots[sessionID] = Snapshot(title: title, chapter: chapter,
            progress: (min(1, max(0, progress)) * 1000).rounded() / 1000, phase: phase, voice: voice, rate: rate, cover: cover)
        if phase == .playing || phase == .loading { playbackSessionID = sessionID }
        else if phase == .paused && playbackSessionID == nil { playbackSessionID = sessionID }
        else if phase == .idle && playbackSessionID == sessionID { playbackSessionID = nil }
        publish()
    }
    func detach(sessionID: UUID) {
        snapshots.removeValue(forKey: sessionID); windows.removeValue(forKey: sessionID)
        focusHistory.removeAll { $0 == sessionID }
        if focusedSessionID == sessionID { focusedSessionID = focusHistory.last }
        if playbackSessionID == sessionID { playbackSessionID = nil }
        publish()
    }
    private func publish() {
        let target = playbackSessionID ?? focusedSessionID
        if activeSessionID != target { activeSessionID = target }
        let snapshot = target.flatMap { snapshots[$0] }
        let title = snapshot?.title ?? "", chapter = snapshot?.chapter ?? ""
        let nextPhase = snapshot?.phase ?? .idle, voice = snapshot?.voice ?? ""
        let nextProgress = snapshot?.progress ?? 0, rate = snapshot?.rate ?? 1
        if bookTitle != title { bookTitle = title }
        if chapterTitle != chapter { chapterTitle = chapter }
        if phase != nextPhase { phase = nextPhase }
        if progress != nextProgress { progress = nextProgress }
        if voiceName != voice { voiceName = voice }
        if speechRate != rate { speechRate = rate }
        ReaderMacNowPlayingController.shared.update(sessionID: playbackSessionID,
            title: title, chapter: chapter, phase: nextPhase, cover: snapshot?.cover)
    }
    private func post(_ name: Notification.Name, to target: UUID?, extra: [String: Any] = [:]) {
        guard let target else { return }
        var info = extra; info["sessionID"] = target
        NotificationCenter.default.post(name: name, object: nil, userInfo: info)
    }
    func playPause() { post(.readerMacToggleSpeech, to: activeSessionID) }
    enum RemoteAction { case play, pause, toggle, stop }
    @discardableResult
    func remoteControl(_ action: RemoteAction) -> Bool {
        guard let target = playbackSessionID, phase != .idle else { return false }
        switch action {
        case .play: post(.readerMacPlaySpeech, to: target)
        case .pause: post(.readerMacPauseSpeech, to: target)
        case .toggle:
            post(phase == .paused ? .readerMacPlaySpeech : .readerMacPauseSpeech, to: target)
        case .stop: post(.readerMacStopSpeech, to: target)
        }
        return true
    }
    func playbackChapter(_ command: ReaderMacReaderCommand) {
        guard command == .previousChapter || command == .nextChapter else { return }
        post(.readerMacReaderCommand, to: activeSessionID, extra: ["command": command.rawValue])
    }
    func stop() { post(.readerMacStopSpeech, to: playbackSessionID ?? focusedSessionID) }
    func showSpeechSettings() {
        let target = focusedSessionID ?? playbackSessionID
        showWindow(for: target)
        post(.readerMacSpeechSettings, to: target)
    }
    func command(_ command: ReaderMacReaderCommand) {
        post(.readerMacReaderCommand, to: focusedSessionID, extra: ["command": command.rawValue])
    }
    func showReaderWindow() { showWindow(for: activeSessionID) }
    private func showWindow(for id: UUID?) {
        guard let id, let window = windows[id]?.window else { return }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

}

// MARK: - 原生 macOS 状态栏播放器
// 此控制器绝不在 App.body / Hub.init 中初始化或触碰系统媒体服务。
// 用户通过「朗读 → 显示菜单栏播放器」首次启用时，才创建 NSStatusItem。
// NSMenu 仅在打开时读取 Hub 当前的轻量快照；不使用 MenuBarExtra/ObservableObject 绑定。

@MainActor
final class ReaderMacStatusBarController: NSObject, NSMenuDelegate {
    static let shared = ReaderMacStatusBarController()
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?

    var isVisible: Bool { statusItem != nil }

    private override init() { super.init() }

    func toggle() { setVisible(!isVisible) }

    func setVisible(_ visible: Bool) {
        if !visible {
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
            }
            statusItem = nil
            statusMenu?.delegate = nil
            statusMenu = nil
            return
        }
        guard statusItem == nil else { return }
        let menu = NSMenu(title: "FeiE 后台朗读")
        menu.autoenablesItems = false
        menu.delegate = self
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let img = NSImage(systemSymbolName: "books.vertical.fill", accessibilityDescription: "FeiE 播放控制")
            img?.isTemplate = true
            button.image = img
            button.toolTip = "FeiE · 后台朗读控制"
        }
        item.menu = menu
        statusMenu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let hub = ReaderMacPlaybackHub.shared
        menu.addItem(label(hub.hasReader ? hub.bookTitle : "FeiE · 尚未打开书籍"))
        if hub.hasReader {
            menu.addItem(label(hub.chapterTitle))
            menu.addItem(label(String(format: "阅读进度 %.1f%% · %@ · %.2fx",
                                     hub.progress * 100, hub.voiceName, hub.speechRate)))
        }
        let phase: String
        switch hub.phase {
        case .idle:    phase = "未播放"
        case .loading: phase = "正在生成语音…"
        case .playing: phase = "正在朗读"
        case .paused:  phase = "已暂停"
        }
        menu.addItem(label("状态：\(phase)"))
        menu.addItem(.separator())
        let toggleName = hub.isLoading ? "取消生成" : (hub.isSpeaking ? "暂停朗读" : "播放／继续朗读")
        menu.addItem(action(toggleName, #selector(togglePlayback(_:)), enabled: hub.hasReader))
        menu.addItem(action("停止朗读", #selector(stopPlayback(_:)), enabled: hub.hasPlayback))
        menu.addItem(.separator())
        menu.addItem(action("上一章", #selector(previousChapter(_:)), enabled: hub.hasReader))
        menu.addItem(action("下一章", #selector(nextChapter(_:)), enabled: hub.hasReader))
        menu.addItem(.separator())
        menu.addItem(action("返回阅读器", #selector(showReader(_:)), enabled: hub.hasReader))
        menu.addItem(action("音色与语速…", #selector(showSettings(_:)), enabled: hub.hasReader))
        menu.addItem(.separator())
        menu.addItem(action("隐藏菜单栏播放器", #selector(hidePlayer(_:))))
    }

    private func label(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ selector: Selector, enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        return item
    }

    @objc private func togglePlayback(_ sender: Any?) { ReaderMacPlaybackHub.shared.playPause() }
    @objc private func stopPlayback(_ sender: Any?) { ReaderMacPlaybackHub.shared.stop() }
    @objc private func previousChapter(_ sender: Any?) { ReaderMacPlaybackHub.shared.playbackChapter(.previousChapter) }
    @objc private func nextChapter(_ sender: Any?) { ReaderMacPlaybackHub.shared.playbackChapter(.nextChapter) }
    @objc private func showReader(_ sender: Any?) { ReaderMacPlaybackHub.shared.showReaderWindow() }
    @objc private func showSettings(_ sender: Any?) { ReaderMacPlaybackHub.shared.showSpeechSettings() }
    @objc private func hidePlayer(_ sender: Any?) { setVisible(false) }
}

// MARK: - 中文菜单

@MainActor
final class ReaderMacMenuLocalizer: NSObject, NSApplicationDelegate {
    private var spaceMonitor: Any?
    private var menuObservers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        for name in [NSMenu.didBeginTrackingNotification, NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification] {
            menuObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { notification in
                MainActor.assumeIsolated {
                    if let menu = notification.object as? NSMenu { MacSimplifiedChineseMenus.translate(menu) }
                }
            })
        }
        DispatchQueue.main.async { [weak self] in self?.translateMenus() }
        // 空格只响应本 App 的键盘事件，不申请辅助功能/输入监控权限，
        // 也不会截获其他应用的空格或系统媒体按键。
        spaceMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 49, !event.isARepeat else { return event }
            let restricted: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
            guard event.modifierFlags.intersection(restricted).isEmpty else { return event }
            guard let window = NSApp.keyWindow, !window.isMiniaturized,
                  NSApp.modalWindow == nil,
                  !(window is NSPanel), ReaderMacPlaybackHub.shared.hasReader else { return event }
            // NSTextField 编辑时的实际 firstResponder 通常是可编辑 NSTextView。
            // 保留搜索、重命名、密钥、语速等输入和系统控件的原生空格行为。
            if let textView = window.firstResponder as? NSTextView, textView.isEditable {
                return event
            }
            if window.firstResponder is NSTextField ||
               window.firstResponder is NSButton ||
               window.firstResponder is NSSlider ||
               window.firstResponder is NSPopUpButton ||
               window.firstResponder is NSComboBox {
                return event
            }
            ReaderMacPlaybackHub.shared.playPause()
            return nil
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        ReaderMacNowPlayingController.shared.clear()
        if let monitor = spaceMonitor { NSEvent.removeMonitor(monitor) }
        spaceMonitor = nil
        menuObservers.forEach(NotificationCenter.default.removeObserver)
        menuObservers.removeAll()
    }

    // Dock 图标右键也可操作后台朗读，菜单按需生成。
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let hub = ReaderMacPlaybackHub.shared
        let menu = NSMenu(title: "FeiE")
        let playback = NSMenuItem(
            title: hub.isSpeaking ? "暂停朗读" : "播放／继续朗读",
            action: #selector(dockPlayPause(_:)), keyEquivalent: ""
        )
        playback.target = self
        playback.isEnabled = hub.hasReader
        menu.addItem(playback)
        let stop = NSMenuItem(title: "停止朗读", action: #selector(dockStop(_:)), keyEquivalent: "")
        stop.target = self
        stop.isEnabled = hub.hasPlayback
        menu.addItem(stop)
        menu.addItem(.separator())
        let show = NSMenuItem(title: "返回阅读器", action: #selector(dockShowReader(_:)), keyEquivalent: "")
        show.target = self
        show.isEnabled = hub.hasReader
        menu.addItem(show)
        return menu
    }

    @objc private func dockPlayPause(_ sender: Any?) { ReaderMacPlaybackHub.shared.playPause() }
    @objc private func dockStop(_ sender: Any?) { ReaderMacPlaybackHub.shared.stop() }
    @objc private func dockShowReader(_ sender: Any?) { ReaderMacPlaybackHub.shared.showReaderWindow() }

    func applicationDidBecomeActive(_ notification: Notification) {
        translateMenus()
    }

    private func translateMenus() {
        guard let menu = NSApp.mainMenu else { return }
        MacSimplifiedChineseMenus.translate(menu)
    }
}

// MARK: - 菜单命令单独拆分，避免 App.body 中巨大的 SwiftUI 类型推断

@MainActor
private struct ReaderMacFileCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("导入书籍…") {
                NotificationCenter.default.post(name: .readerMacImportBooks, object: nil)
            }
            .keyboardShortcut("o", modifiers: .command)
        }
    }
}

@MainActor
private struct ReaderMacReadingCommands: Commands {
    private var hub: ReaderMacPlaybackHub { ReaderMacPlaybackHub.shared }

    var body: some Commands {
        CommandMenu("阅读") {
            Button("显示／隐藏章节目录") { hub.command(.chapters) }
                .keyboardShortcut("l", modifiers: .command)
            Divider()
            Button("搜索正文") { hub.command(.search) }
                .keyboardShortcut("f", modifiers: .command)
            Button("查找下一个") { hub.command(.searchNext) }
                .keyboardShortcut("g", modifiers: .command)
            Button("查找上一个") { hub.command(.searchPrevious) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
            Divider()
            Button("添加／取消当前位置书签") { hub.command(.toggleBookmark) }
                .keyboardShortcut("d", modifiers: .command)
            Divider()
            Button("放大字体") { hub.command(.fontIncrease) }
                .keyboardShortcut("=", modifiers: .command)
            Button("缩小字体") { hub.command(.fontDecrease) }
                .keyboardShortcut("-", modifiers: .command)
            Button("恢复默认字号") { hub.command(.fontReset) }
                .keyboardShortcut("0", modifiers: .command)
            Button("主题与字体…") { hub.command(.typography) }
            Divider()
            Button("滚动模式") { hub.command(.modeScroll) }
                .keyboardShortcut("1", modifiers: .command)
            Button("淡入淡出模式") { hub.command(.modeFade) }
                .keyboardShortcut("2", modifiers: .command)
            Divider()
            Button("上一章") { hub.command(.previousChapter) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("下一章") { hub.command(.nextChapter) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("上一页／上一章节") { hub.command(.previousPage) }
                .keyboardShortcut("[", modifiers: .command)
            Button("下一页／下一章节") { hub.command(.nextPage) }
                .keyboardShortcut("]", modifiers: .command)
        }
    }
}

@MainActor
private struct ReaderMacSpeechCommands: Commands {
    private var hub: ReaderMacPlaybackHub { ReaderMacPlaybackHub.shared }

    var body: some Commands {
        CommandMenu("朗读") {
            // 空格由 NSEvent 本地监控处理，防止菜单快捷键吞掉文本框中的空格。
            Button("播放／暂停朗读（空格）") { hub.playPause() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Button("停止朗读") { hub.stop() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            Divider()
            Button("音色与语速…") { hub.showSpeechSettings() }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            Divider()
            Button("显示／隐藏菜单栏播放器") {
                ReaderMacStatusBarController.shared.toggle()
            }
        }
    }
}

@main
struct ReaderMacApp: App {
    @StateObject private var library = MacBookStore()
    @NSApplicationDelegateAdaptor(ReaderMacMenuLocalizer.self) private var menuLocalizer

    var body: some Scene {
        WindowGroup {
            MacContentView(store: library)
                .environment(\.locale, Locale(identifier: "zh_Hans_CN"))
        }
        .defaultSize(width: 1000, height: 700)
        .commands {
            ReaderMacFileCommands()
            ReaderMacReadingCommands()
            ReaderMacSpeechCommands()
        }

    }
}
