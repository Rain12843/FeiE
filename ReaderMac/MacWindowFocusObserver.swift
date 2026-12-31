import AppKit
import SwiftUI

/// Tracks the actual host window, rather than the lifetime of a SwiftUI reader.
struct MacWindowFocusObserver: NSViewRepresentable {
    var onWindow: ((NSWindow) -> Void)? = nil
    var onChange: (Bool) -> Void
    func makeNSView(context: Context) -> FocusView { FocusView() }
    func updateNSView(_ view: FocusView, context: Context) {
        view.onWindow = onWindow
        view.onChange = onChange
        view.publishSoon()
    }
    static func dismantleNSView(_ view: FocusView, coordinator: ()) { view.disconnect() }

    final class FocusView: NSView {
        var onChange: ((Bool) -> Void)?
        var onWindow: ((NSWindow) -> Void)?
        private var observers: [NSObjectProtocol] = []
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeObservers()
            guard let window else { return }
            for event in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: event, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.publishSoon() }
                })
            }
            publishSoon()
        }
        func publishSoon() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                self.onWindow?(window)
                self.onChange?(window.isKeyWindow)
            }
        }
        private func removeObservers() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
        }
        func disconnect() { removeObservers(); onChange = nil; onWindow = nil }
        deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }
    }
}
