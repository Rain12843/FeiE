import ActivityKit
import Foundation

@available(iOS 16.1, *)
@MainActor
/// Migration-only bridge: retires activities created by earlier releases.
final class ReaderLiveActivityManager {
    static let shared = ReaderLiveActivityManager()

    private var operationTask: Task<Void, Never>?
    private let endActivities: (String?) async -> Void
    init(endActivities: ((String?) async -> Void)? = nil) {
        self.endActivities = endActivities ?? { bookID in
            let targets = Activity<ReaderActivityAttributes>.activities.filter { item in
                guard let bookID, !bookID.isEmpty else { return true }
                return item.attributes.bookID == bookID
            }
            for target in targets {
                if #available(iOS 16.2, *) {
                    await target.end(nil, dismissalPolicy: .immediate)
                } else {
                    await target.end(using: nil, dismissalPolicy: .immediate)
                }
            }
        }
    }

    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = operationTask
        operationTask = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    /// Intents must finish publishing before iOS can suspend the paused app.
    func waitForPendingUpdates() async {
        await operationTask?.value
    }

    func end(bookID: String? = nil) {
        enqueue { [weak self] in
            await self?.endActivities(bookID)
        }
    }
}
