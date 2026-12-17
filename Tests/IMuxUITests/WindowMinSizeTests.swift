import Foundation
import TmuxTestSupport
import SwiftUI
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// The terminal area has a minimum size, and the window cannot be dragged smaller than it (user feedback 2026-10-16: the terminal on the right could be shrunk without limit).
///
/// The criterion is `NSWindow.contentMinSize`: AppKit clamps to it when the user drags the window edge; in code
/// `setContentSize` is not bound by it, so "measure the size after setting it small" cannot be the criterion.
/// `NSHostingView` writes SwiftUI's minimum size over only during the window's layout pass (measured:
/// it is still 0 after `hosting.layoutSubtreeIfNeeded()` and only appears after `window.layoutIfNeeded()`), so poll.
@Suite("Window minimum size", .serialized, .tmux(.session))
@MainActor
struct WindowMinSizeTests {
    private func settledMinSize(_ window: NSWindow, notEqualTo old: NSSize) async throws -> NSSize {
        for _ in 0..<50 {
            window.layoutIfNeeded()
            if window.contentMinSize != old { return window.contentMinSize }
            try await Task.sleep(for: .milliseconds(20))
        }
        return window.contentMinSize
    }

    @Test("The window's minimum content size is no smaller than the sidebar's minimum width + the terminal area's minimum size")
    func windowMinSizeCoversTerminalMinimum() async throws {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux = try TmuxDiscovery.find().path
        defer { _ = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["-L", socket, "new-session", "-d", "-s", "t", "-x", "80", "-y", "24"]
        try process.run()
        process.waitUntilExit()

        let session = IMuxSession(socketName: socket, tmuxPath: tmux)
        try await session.start()
        let hosting = NSHostingView(rootView: ContentView(session: session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting

        let minimum = try await settledMinSize(window, notEqualTo: .zero)
        #expect(minimum.width >= IMuxMetric.sidebarWidthRange.lowerBound + IMuxMetric.terminalMinWidth,
                "got \(minimum)")
        #expect(minimum.height >= IMuxMetric.terminalMinHeight, "got \(minimum)")

        window.close()
        await session.shutdown()
    }
}
