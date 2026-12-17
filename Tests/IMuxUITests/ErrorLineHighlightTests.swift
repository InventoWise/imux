import AppKit
import Foundation
import SwiftTerm
import Testing
@testable import IMuxUI

/// Faint background on terminal error lines (`ErrorLineHighlight`): which lines, the switch, following scrollback scrolling. Fed to a real SwiftTerm view (headless).
@Suite("terminal error line highlight")
@MainActor
struct ErrorLineHighlightTests {
    private func view(_ lines: [String]) -> TerminalView {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 120))
        // ESC[31m: colors applied by the program itself do not affect the criterion (what is judged is the text in the cells).
        view.feed(text: lines.joined(separator: "\r\n"))
        return view
    }

    @Test("not counted when off; once on, marks the error lines in the visible area, colored ones and ones with a timestamp prefix count too")
    func rowsWhenEnabled() throws {
        let view = view(["ok", "\u{1B}[31m[ERROR] [Startup] refusing\u{1B}[0m", "[INFO] no ERROR here",
                         "[12:00:00.000] ERROR (api): boom", "done"])
        let highlight = ErrorLineHighlight()
        highlight.view = view
        highlight.recompute()
        #expect(highlight.rows.isEmpty)
        highlight.isEnabled = true
        let top = view.getTerminal().buffer.yDisp
        #expect(top == 0)
        #expect(highlight.rows == [1, 3])
        highlight.isEnabled = false
        #expect(highlight.rows.isEmpty)
    }

    @Test("line numbers are visible-area coordinates: they move along when content scrolls into the scrollback")
    func rowsFollowViewport() {
        let lines = (0..<30).map { $0 == 25 ? "panic: boom" : "line \($0)" }
        let view = view(lines)
        let highlight = ErrorLineHighlight()
        highlight.view = view
        highlight.isEnabled = true
        let terminal = view.getTerminal()
        #expect(highlight.rows == [25 - terminal.buffer.yDisp])
        view.scrollTo(row: 0)
        highlight.recompute()
        #expect(highlight.rows.isEmpty)
    }
}
