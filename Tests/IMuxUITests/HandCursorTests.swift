import AppKit
import SwiftUI
import Testing
@testable import IMuxUI

/// Hand cursor area (`handCursorArea`, which `imuxHandCursor` uses on macOS 14).
///
/// Since macOS 15 `imuxHandCursor` uses SwiftUI's `pointerStyle(.link)`: SwiftUI takes over the cursor in the host view,
/// and the cursor rect is covered (owner report on macOS 26, 2026-10-26: not a single hand cursor shows; the cause is inferred). `pointerStyle` has no queryable view,
/// so only the macOS 14 path is pinned here.
///
/// The cursor itself (whether pointingHand is really shown) cannot be automated: the cursor rect only takes effect in a real
/// mouse event stream, and injecting mouse events from outside needs the accessibility permission — measured unobtainable in this environment
/// (`CGPreflightPostEventAccess() == false`), and `CGWarpMouseCursorPosition` only moves the
/// position without generating events. What is pinned here are two hard constraints that **can be verified without the permission**:
///
/// 1. The cursor NSView in the background really entered the view hierarchy and has a non-zero size — the cursor rect
///    hangs on it, and if it does not grow out, the hand cursor silently fails entirely.
/// 2. `hitTest` is always nil — if it swallowed clicks, every button with a hand cursor would go dead on the spot,
///    which is far worse than having no hand cursor.
@MainActor
struct HandCursorTests {

    /// Install a view carrying `imuxHandCursor` into an offscreen window and finish layout.
    /// The window must stay alive (the view's cursor rect is registered on the window), so it is returned along with it.
    private func makeHost() -> (window: NSWindow, host: NSView) {
        let host = NSHostingView(rootView:
            Rectangle().frame(width: 60, height: 24).handCursorArea())
        host.frame = NSRect(x: 0, y: 0, width: 60, height: 24)
        let window = NSWindow(contentRect: host.frame,
                              styleMask: .borderless,
                              backing: .buffered,
                              defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func findCursorView(in root: NSView) -> NSView? {
        if String(describing: type(of: root)).contains("HandCursorView") { return root }
        for sub in root.subviews {
            if let hit = findCursorView(in: sub) { return hit }
        }
        return nil
    }

    @Test("the cursor area entered the view hierarchy and has a non-zero size")
    func cursorAreaMaterializes() throws {
        let (window, host) = makeHost()
        let cursor = try #require(findCursorView(in: host),
                                  "the HandCursorView in the background did not enter the hierarchy")
        #expect(cursor.frame.width > 0)
        #expect(cursor.frame.height > 0)
        _ = window // keep alive until the assertions end
    }

    @Test("hitTest is always nil: the cursor area never swallows clicks")
    func cursorAreaNeverSwallowsClicks() throws {
        let (window, host) = makeHost()
        let cursor = try #require(findCursorView(in: host))
        let superview = try #require(cursor.superview)
        // The argument of hitTest is in the **parent view's** coordinate system. Hit the exact center — if the point that should hit most does not hit,
        // the edges surely will not.
        let center = NSPoint(x: cursor.frame.midX, y: cursor.frame.midY)
        #expect(cursor.hitTest(center) == nil)
        _ = (window, superview)
    }
}
