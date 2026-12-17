import AppKit
import SwiftTerm
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// Pane focus: routing of Cmd+W (pure logic) and the AppKit half (real window, real view).
@Suite("pane focus", .serialized)
@MainActor
struct PaneFocusTests {
    // MARK: - What Cmd+W closes

    @Test("what Cmd+W closes", arguments: [
        // with splits, close the focused pane
        (2, "%1" as String?, "@0" as String?, CloseTarget.pane("%1") as CloseTarget?),
        // when only one pane is left close nothing: the last pane is not closed by this path (closing it would leave
        // a blank panel), to close it go close the session in the left sidebar
        (1, "%0", "@0", nil),
        // when the focus is unknown close nothing, and do not fall back to closing the whole window
        (3, nil, "@0", nil),
        // nothing to do when nothing is selected
        (2, "%1", nil, nil),
    ])
    func closeFocusedTarget(paneCount: Int, focusedPaneID: String?, windowID: String?,
                            expected: CloseTarget?) {
        #expect(CloseTarget.forCloseFocused(paneCount: paneCount, focusedPaneID: focusedPaneID,
                                            windowID: windowID) == expected)
    }

    // MARK: - AppKit: click and focus

    private func makeTerminal(paneID: String) -> FocusClaimingTerminalView {
        var options = TerminalOptions.default
        options.cols = 40
        options.rows = 20
        options.regionalIndicatorWidth = .narrow
        let view = FocusClaimingTerminalView(
            frame: CGRect(x: 0, y: 0, width: 400, height: 400), font: nil, options: options)
        view.paneID = paneID
        return view
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        // otherwise the release in close() stacks with ARC into a double release (hit in measurement in this project).
        window.isReleasedWhenClosed = false
        return window
    }

    private func clickEvent(in window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 10, y: 10), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    /// This guards a measured AppKit fact: **SwiftTerm's `mouseDown` does not call
    /// `makeFirstResponder`** (it only handles selection), and AppKit does not automatically
    /// change the first responder on click. Without overriding it, clicking another pane only moves things visually,
    /// and the keyboard stays on the original one — the user would think the app is stuck.
    @Test("clicking a pane takes the keyboard focus")
    func clickingPaneTakesKeyboardFocus() throws {
        let window = makeWindow()
        let left = makeTerminal(paneID: "%0")
        let right = makeTerminal(paneID: "%1")
        right.frame = CGRect(x: 400, y: 0, width: 400, height: 400)
        window.contentView?.addSubview(left)
        window.contentView?.addSubview(right)
        window.makeFirstResponder(left)
        try #require(window.firstResponder === left, "precondition does not hold")

        var requested: String?
        right.onFocusRequested = { requested = "%1" }
        right.mouseDown(with: clickEvent(in: window))

        #expect(requested == "%1", "the click did not send out the GUI focus request")
        #expect(window.firstResponder === right, "the click did not move the keyboard focus over")
        window.close()
    }

    /// After a split one window has N terminal views, and each goes through
    /// `viewDidMoveToWindow` when entering the window. Without a gate, who gets the focus depends on SwiftUI's creation order
    /// — after the user splits, the cursor would inexplicably jump to another pane.
    @Test("only the focus pane grabs focus when entering the window")
    func onlyFocusedPaneClaimsOnAppear() {
        let window = makeWindow()
        let quiet = makeTerminal(paneID: "%0")
        let claiming = makeTerminal(paneID: "%1")
        claiming.claimsFocusOnAppear = true

        // Add the non-grabbing one first: if it grabbed, the later assertion would catch it.
        window.contentView?.addSubview(quiet)
        #expect(window.firstResponder !== quiet, "a pane not designated as focus grabbed the focus")

        window.contentView?.addSubview(claiming)
        #expect(window.firstResponder === claiming, "the focus pane did not get the focus after entering the window")
        window.close()
    }

    /// Keyboard focus movement (Cmd+Opt+arrow keys) and auto focus after a split both rely on it.
    /// A "first terminal in the tree" like `TerminalFocus.terminal(in:)` is bound to pick wrong under splits.
    @Test("hand the focus to the specified view by paneID")
    func focusFindsTheRightPaneView() throws {
        let window = makeWindow()
        let left = makeTerminal(paneID: "%0")
        let right = makeTerminal(paneID: "%1")
        right.frame = CGRect(x: 400, y: 0, width: 400, height: 400)
        window.contentView?.addSubview(left)
        window.contentView?.addSubview(right)
        window.makeFirstResponder(left)
        try #require(window.firstResponder === left)

        #expect(TerminalFocus.focus(paneID: "%1", in: window))
        #expect(window.firstResponder === right)

        #expect(TerminalFocus.focus(paneID: "%0", in: window))
        #expect(window.firstResponder === left)
        window.close()
    }

    @Test("silent no-op when that pane cannot be found")
    func focusOnUnknownPaneIsANoOp() throws {
        let window = makeWindow()
        let only = makeTerminal(paneID: "%0")
        window.contentView?.addSubview(only)
        window.makeFirstResponder(only)

        #expect(!TerminalFocus.focus(paneID: "%9", in: window))
        #expect(window.firstResponder === only, "the focus must not be lost when the target cannot be found")
        window.close()
    }
}
