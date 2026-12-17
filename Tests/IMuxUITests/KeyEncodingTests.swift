import AppKit
import SwiftTerm
import Testing
@testable import IMuxUI

/// View-side key encoding changes with pane output — the common mechanism of the two key defects in the T7 acceptance.
///
/// SwiftTerm fully implements the kitty keyboard protocol: `CSI > 1 u` in pane output switches the view
/// into CSI-u encoding (Ctrl+C goes from `03` to `1b[99;5u`). When one shared view switches
/// sessions (decision D3), this state leaks across sessions — scratch's zsh receiving
/// CSI-u produces the `9;5u` residue seen in the acceptance screenshot.
@Suite("key encoding and kitty state")
@MainActor
struct KeyEncodingTests {
    private func makeWiredView() -> (TerminalView, () -> [UInt8]) {
        var options = TerminalOptions.default
        options.cols = 80
        options.rows = 24
        options.regionalIndicatorWidth = .narrow
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 480),
                                font: nil, options: options)
        let coordinator = TerminalViewCoordinator()
        var captured: [UInt8] = []
        coordinator.onInput = { captured.append(contentsOf: $0) }
        view.terminalDelegate = coordinator
        // The closure holds the coordinator, preventing it from being released before the assertions.
        return (view, { _ = coordinator; return captured })
    }

    private func pressCtrlC(on view: TerminalView) {
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
            context: nil, characters: "\u{03}", charactersIgnoringModifiers: "c",
            isARepeat: false, keyCode: 8)!
        view.keyDown(with: event)
    }

    @Test("in legacy state Ctrl+C is encoded as 03")
    func ctrlCIsRawInLegacyMode() {
        let (view, captured) = makeWiredView()
        pressCtrlC(on: view)
        #expect(captured() == [0x03], "got \(captured().map { String(format: "%02x", $0) })")
    }

    /// The leak mechanism itself: after pane output switches the view into kitty state, Ctrl+C becomes CSI-u.
    /// This behavior is **correct** for a kitty-state pane — the problem is only that the state persists across sessions.
    @Test("a kitty push in pane output changes Ctrl+C's encoding")
    func kittyPushFromPaneOutputChangesCtrlC() {
        let (view, captured) = makeWiredView()
        view.feed(text: "\u{1B}[>1u")           // the sequence Claude Code pushes on start / redraw
        pressCtrlC(on: view)
        let hex = captured().map { String(format: "%02x", $0) }.joined(separator: " ")
        #expect(String(decoding: captured(), as: UTF8.self) == "\u{1B}[99;5u",
                "kitty state should encode as CSI-u, got \(hex)")
    }

    /// Basis of the fix: RIS (`ESC c`) clears the kitty flags together with the stack
    /// (SwiftTerm's `setup(isReset:)`, confirmed by reading the source).
    /// PaneStateRestorer injects it before every rebuild, so switching session no longer carries over the previous
    /// pane's keyboard protocol state.
    @Test("RIS clears the kitty state, Ctrl+C goes back to 03")
    func risResetsKittyStateBackToLegacy() {
        let (view, captured) = makeWiredView()
        view.feed(text: "\u{1B}[>1u")
        view.feed(text: "\u{1B}c")
        pressCtrlC(on: view)
        #expect(captured() == [0x03],
                "should be back to legacy encoding after RIS, got \(captured().map { String(format: "%02x", $0) })")
    }
}
