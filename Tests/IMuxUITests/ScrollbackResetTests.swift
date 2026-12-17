import AppKit
import SwiftTerm
import Testing
@testable import IMuxUI

/// After scrolling back through the scrollback and then receiving RIS (`ESC c`), the viewport must not get stuck at the top of the new buffer.
///
/// The incident (owner report, 2026-12-13, iMux 0.2.15): the api session ran `tsx watch` and the logs had been scrolled; when tsx restarted it sent
/// `ESC c`, after which the screen froze on "Debugger listening / a stack of prompts", unchanged by Ctrl-C, Ctrl-L, or switching sessions away and back,
/// while the tmux-side screen and cursor were normal throughout. SwiftTerm's RIS swaps in a new buffer (`yDisp` goes to 0) but does not clear
/// `userScrolling`, so afterwards every output line only pushes `yBase`, the viewport stays at row 0 forever, and the cursor ends up outside the viewport.
/// The restore on a session switch also feeds RIS first (`PaneStateRestorer`), so that cannot rescue it either.
@MainActor
@Suite struct ScrollbackResetTests {
    private func makeTerminal() -> FocusClaimingTerminalView {
        let view = FocusClaimingTerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                             font: nil, options: .default)
        view.getTerminal().resize(cols: 80, rows: 24)
        return view
    }

    private func lastVisibleLine(_ view: TerminalView) -> String {
        let terminal = view.getTerminal()
        return terminal.getLine(row: terminal.rows - 1)?.translateToString(trimRight: true) ?? ""
    }

    @Test("ESC c received after scrolling back: viewport returns to the bottom and follows new output")
    func risAfterScrollBackFollowsOutput() {
        let view = makeTerminal()
        for i in 0..<300 { view.feed(text: "log line \(i)\r\n") }
        view.scrollTo(row: 100)
        #expect(view.getTerminal().getTopVisibleRow() == 100)

        view.feed(text: "\u{1B}c")
        view.feed(text: "Debugger listening\r\nFor help\r\n")
        for _ in 0..<60 { view.feed(text: "prompt %\r\n") }
        view.feed(text: "prompt % last")

        #expect(lastVisibleLine(view) == "prompt % last", "the cursor's row must be inside the viewport")
        #expect(view.scrollPosition == 1, "viewport is pinned to the bottom")
    }

    @Test("After leaving the alternate screen (vim exit) the viewport returns to the bottom")
    func leavingAlternateScreenSnapsToBottom() {
        let view = makeTerminal()
        for i in 0..<300 { view.feed(text: "log line \(i)\r\n") }
        view.scrollTo(row: 100)
        view.feed(text: "\u{1B}[?1049h")
        view.feed(text: "\u{1B}[?1049l")
        for _ in 0..<5 { view.feed(text: "\r\nprompt %") }

        #expect(lastVisibleLine(view) == "prompt %")
    }
}
