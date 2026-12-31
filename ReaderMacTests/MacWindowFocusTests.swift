import XCTest
import AppKit
@testable import ReaderMac

@MainActor final class MacWindowFocusTests: XCTestCase {
    private final class FocusWindow: NSWindow {
        var focused = false
        override var isKeyWindow: Bool { focused }
        func setFocus(_ value: Bool) {
            focused = value
            NotificationCenter.default.post(name: value ? NSWindow.didBecomeKeyNotification : NSWindow.didResignKeyNotification, object: self)
        }
    }
    func testReturningToEarlierWindowRebindsCommandSession() async throws {
        let hub = ReaderMacPlaybackHub.shared
        let firstID = UUID(), secondID = UUID()
        func make(_ id: UUID) -> FocusWindow {
            let window = FocusWindow(contentRect: NSRect(x: 100, y: 100, width: 160, height: 120),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let observer = MacWindowFocusObserver.FocusView()
            observer.onChange = { active in if active { hub.attach(sessionID: id, title: id.uuidString) } }
            window.contentView = observer
            return window
        }
        // Deterministic notification integration test. OS foreground activation
        // is unavailable in a background XCTest host; only key-state is supplied.
        // The production NSView attachment and notification observers run unchanged.
        let first = make(firstID), second = make(secondID)
        defer { first.close(); second.close(); hub.detach(sessionID: firstID); hub.detach(sessionID: secondID) }
        second.setFocus(false)
        first.setFocus(true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(first.isKeyWindow, "Fixture must supply key-window state")
        XCTAssertEqual(hub.activeSessionID, firstID)
        first.setFocus(false)
        second.setFocus(true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(hub.activeSessionID, secondID)
        second.setFocus(false)
        first.setFocus(true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(hub.activeSessionID, firstID)
        hub.detach(sessionID: secondID)
        XCTAssertEqual(hub.activeSessionID, firstID)
    }
}
