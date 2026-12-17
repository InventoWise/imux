import AppKit
import Foundation
import SwiftTerm
import Testing
@testable import IMuxUI

/// Title-bar terminal search (`TerminalSearch`): matching rules and the coordinates of visible-area highlights. Fed a real SwiftTerm `Terminal` (headless).
@Suite("Terminal search: matching and highlight coordinates")
@MainActor
struct TerminalSearchTests {
    final class NullDelegate: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private func terminal(_ text: String, cols: Int = 40, rows: Int = 6) -> (Terminal, NullDelegate) {
        let delegate = NullDelegate()
        var options = TerminalOptions.default
        options.cols = cols; options.rows = rows
        let terminal = Terminal(delegate: delegate, options: options)
        terminal.feed(text: text)
        return (terminal, delegate)
    }

    @Test("Case-insensitive, non-overlapping, several per line")
    func matching() {
        func m(_ s: String, _ q: String) -> [Range<Int>] { TerminalSearch.matches(Array(s), query: q) }
        #expect(m("Error error ERROR", "error") == [0..<5, 6..<11, 12..<17])
        #expect(m("aaaa", "aa") == [0..<2, 2..<4])
        #expect(m("abc", "") == [])
        #expect(m("ab", "abc") == [])
        #expect(m("İstanbul", "i̇s").count <= 1, "a letter that lowercases to more than one glyph must not crash")
    }

    @Test("Highlight coordinates count in cells: a wide character takes two cells, and the row is the visible-area row; carries the glyphs to redraw")
    func hitsInCells() {
        let (t, d) = terminal("hello world\r\n中文 hello\r\nnothing")
        let hits = TerminalSearch.visibleHits(in: t, query: "hello")
        #expect(hits.map { [$0.row, $0.col, $0.width] } == [[0, 0, 5], [1, 5, 5]])
        #expect(hits[0].glyphs.map(\.text).joined() == "hello")
        let wide = TerminalSearch.visibleHits(in: t, query: "中文")
        #expect(wide.map { [$0.row, $0.col, $0.width] } == [[1, 0, 4]])
        #expect(wide[0].glyphs.map(\.col) == [0, 2])
        withExtendedLifetime(d) {}
    }

    @Test("The whole buffer is counted by row (including scrollback scrolled off screen), and the row number uses the same coordinate as yDisp")
    func rowCountsIncludeScrollback() {
        let lines = (0..<20).map { $0 % 5 == 0 ? "match \($0) match" : "line \($0)" }
        let (t, d) = terminal(lines.joined(separator: "\r\n"), rows: 6)
        let counts = TerminalSearch.rowCounts(in: t, query: "match")
        #expect(counts.map(\.row) == [0, 5, 10, 15])
        #expect(counts.allSatisfy { $0.count == 2 })
        #expect(t.buffer.yDisp == 14, "the first 14 rows are in the scrollback")
        withExtendedLifetime(d) {}
    }

    @Test("Clearing the query: no highlights, count reset to zero")
    func clearing() {
        let search = TerminalSearch()
        search.query = "x"
        search.query = ""
        #expect(search.hits.isEmpty && search.total == 0 && search.current == 0)
    }

    @Test("↩ / ⇧↩: search from the top of the screen, mark the current one, wrap around at the end; ones not on screen are scrolled to")
    func navigation() throws {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 120))
        let lines = (0..<30).map { $0 == 2 || $0 == 25 ? "hit \($0)" : "line \($0)" }
        view.feed(text: lines.joined(separator: "\r\n"))
        let terminal = view.getTerminal()
        let search = TerminalSearch()
        search.view = view
        search.query = "hit"
        #expect(search.total == 2 && search.current == 0)

        search.next()   // the screen is at the bottom: the first one is the one on row 25
        #expect(search.current == 2)
        #expect(search.hits.filter(\.isCurrent).count == 1)

        search.next()   // wrap around to row 2: it is in the scrollback, so scroll up
        #expect(search.current == 1)
        #expect(terminal.buffer.yDisp <= 2)
        let current = try #require(search.hits.first { $0.isCurrent })
        #expect(current.row == 2 - terminal.buffer.yDisp)

        search.previous()
        #expect(search.current == 2)
    }
}
