import CoreFoundation
import Foundation

/// Commands emitted by Lock Screen / Dynamic Island Live Activity buttons.
enum ReaderLiveActivityCommand: String {
    case togglePlayback // Compatibility with intents queued by earlier builds.
    case playbackPlay
    case playbackPause
    case previousChapter
    case nextChapter

    var isPlaybackCommand: Bool {
        switch self {
        case .togglePlayback, .playbackPlay, .playbackPause: return true
        case .previousChapter, .nextChapter: return false
        }
    }
}

/// Routes commands to the active ReaderView. If the intent executes in another process,
/// it queues the command in the shared App Group and posts a Darwin notification.
@MainActor
final class ReaderLiveActivityCommandRouter {
    static let shared = ReaderLiveActivityCommandRouter()

    typealias Handler = (ReaderLiveActivityCommand) -> Void
    private var activeBookID: String?
    private var readyBookID: String?
    private var handler: Handler?
    private var synchronize: (() async -> Void)?
    private var isObservingSharedCommands = false
    private var sharedCommandPollTimer: Timer?

    private let pendingBookKey = "Reader.LiveActivity.PendingBookID"
    private let pendingCommandsKey = "Reader.LiveActivity.PendingCommands"
    private static let darwinNotificationName: CFString = CFStringCreateWithCString(
        nil,
        "com.remark.Reader.LiveActivityCommand",
        CFStringBuiltInEncodings.UTF8.rawValue
    )!

    private var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: ReaderLiveActivityCoverStore.appGroupIdentifier) ?? .standard
    }

    private init() {}

    func register(bookID: String, synchronize: (() async -> Void)? = nil, handler: @escaping Handler) {
        activeBookID = bookID
        readyBookID = nil
        self.handler = handler
        self.synchronize = synchronize
        startObservingSharedCommands()
        startSharedCommandPolling()
    }

    func markReady(bookID: String) {
        guard activeBookID == bookID, handler != nil else { return }
        readyBookID = bookID
        drainPendingCommands(for: bookID)
    }

    func unregister(bookID: String) {
        guard activeBookID == bookID else { return }
        activeBookID = nil
        readyBookID = nil
        handler = nil
        synchronize = nil
        sharedCommandPollTimer?.invalidate()
        sharedCommandPollTimer = nil
    }

    /// True means the command was handed to the currently registered reader.
    /// A queued fallback is NOT confirmation that playback changed: while the
    /// app is suspended, iOS may not resume its consumer until authentication.
    @discardableResult
    func sendAndWait(_ command: ReaderLiveActivityCommand, bookID: String) async -> Bool {
        let canExecuteNow = activeBookID == bookID && readyBookID == bookID && handler != nil
        send(command, bookID: bookID)
        guard canExecuteNow else { return false }
        await synchronize?()
        return true
    }

    func send(_ command: ReaderLiveActivityCommand, bookID: String) {
        guard !bookID.isEmpty else { return }
        if executeIfReady(command, bookID: bookID) { return }

        // Playback commands are target-state commands. Only the most recent play/pause
        // request is retained, so fast taps cannot replay a stale stack of toggles.
        let defaults = sharedDefaults
        let queuedBookID = defaults.string(forKey: pendingBookKey)
        var queue = queuedBookID == bookID
            ? (defaults.stringArray(forKey: pendingCommandsKey) ?? [])
            : []
        if command.isPlaybackCommand {
            queue.removeAll { raw in
                guard let queued = ReaderLiveActivityCommand(rawValue: raw) else { return false }
                return queued.isPlaybackCommand
            }
        }
        queue.append(command.rawValue)
        defaults.set(bookID, forKey: pendingBookKey)
        defaults.set(Array(queue.suffix(8)), forKey: pendingCommandsKey)
        defaults.synchronize()
        postSharedCommandNotification()
    }

    /// Native transport must fail instead of replaying a queued command on unlock.
    @discardableResult
    func executeIfReady(_ command: ReaderLiveActivityCommand, bookID: String) -> Bool {
        guard activeBookID == bookID, readyBookID == bookID, let handler else { return false }
        handler(command)
        return true
    }

    /// Darwin notifications can be coalesced. A low-frequency fallback drains any
    /// shared command missed during a Home/Lock transition while the audio app runs.
    /// iOS suspends timers with the process; AudioPlaybackIntent handles locked taps in-app.
    private func startSharedCommandPolling() {
        guard sharedCommandPollTimer == nil else { return }
        let timer = Timer(timeInterval: 0.6, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSharedCommandNotification()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        sharedCommandPollTimer = timer
    }

    private func startObservingSharedCommands() {
        guard !isObservingSharedCommands else { return }
        isObservingSharedCommands = true

        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, _, _, _, _ in
                Task { @MainActor in
                    ReaderLiveActivityCommandRouter.shared.handleSharedCommandNotification()
                }
            },
            Self.darwinNotificationName,
            nil,
            .deliverImmediately
        )
    }

    private func postSharedCommandNotification() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(rawValue: Self.darwinNotificationName),
            nil,
            nil,
            true
        )
    }

    private func handleSharedCommandNotification() {
        guard let bookID = activeBookID, readyBookID == bookID else { return }
        drainPendingCommands(for: bookID)
    }

    private func drainPendingCommands(for bookID: String) {
        let defaults = sharedDefaults
        var queue: [String] = []

        if defaults.string(forKey: pendingBookKey) == bookID {
            queue = defaults.stringArray(forKey: pendingCommandsKey) ?? []
            defaults.removeObject(forKey: pendingBookKey)
            defaults.removeObject(forKey: pendingCommandsKey)
            defaults.synchronize()
        } else {
            // Migrate any queue left by a build that used UserDefaults.standard.
            let legacyDefaults = UserDefaults.standard
            if legacyDefaults.string(forKey: pendingBookKey) == bookID {
                queue = legacyDefaults.stringArray(forKey: pendingCommandsKey) ?? []
                legacyDefaults.removeObject(forKey: pendingBookKey)
                legacyDefaults.removeObject(forKey: pendingCommandsKey)
            }
        }

        guard let handler else { return }
        for rawValue in queue {
            guard let command = ReaderLiveActivityCommand(rawValue: rawValue) else { continue }
            handler(command)
        }
    }
}

