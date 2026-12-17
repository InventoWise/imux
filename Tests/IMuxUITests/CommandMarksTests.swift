import Foundation
import SwiftTerm
import Testing
@testable import IMuxUI

@Suite("command status bar: OSC 133 splitting and marks")
@MainActor
struct CommandMarksTests {
    private let esc = "\u{1B}"
    private func osc(_ body: String, st: Bool = false) -> String { "\(esc)]133;\(body)" + (st ? "\(esc)\\" : "\u{07}") }

    // MARK: - Scanner

    @Test("C and D split before the sequence, A after it; the sequence itself passes through as usual")
    func splitsAroundSequences() {
        var scanner = CommandMarkScanner()
        let text = "out" + osc("D;1") + osc("A") + "$ ls" + osc("C") + "x"
        let segments = scanner.split(Array(text.utf8))
        #expect(segments == [
            .bytes(Array("out".utf8)),
            .commandEnd(exitCode: 1), .bytes(Array(osc("D;1").utf8)),
            .bytes(Array(osc("A").utf8)), .promptStart,
            .bytes(Array("$ ls".utf8)),
            .commandStart, .bytes(Array(osc("C").utf8)),
            .bytes(Array("x".utf8)),
        ])
    }

    @Test("D terminated by ST and without an exit code is recognized too; other actions such as B pass through unchanged")
    func terminatorsAndOtherActions() {
        var scanner = CommandMarkScanner()
        #expect(scanner.split(Array(osc("D", st: true).utf8)).first == .commandEnd(exitCode: nil))
        var other = CommandMarkScanner()
        #expect(other.split(Array(osc("B").utf8)) == [.bytes(Array(osc("B").utf8))])
    }

    @Test("a half sequence across chunks is kept for the next batch and recognized once joined")
    func carriesAcrossChunks() {
        var scanner = CommandMarkScanner()
        let whole = Array(("ab" + osc("D;2") + "cd").utf8)
        let first = scanner.split(Array(whole[0..<6]))
        #expect(first == [.bytes(Array("ab".utf8))])
        let second = scanner.split(Array(whole[6...]))
        #expect(second.first == .commandEnd(exitCode: 2))
        #expect(second.last == .bytes(Array("cd".utf8)))
    }

    @Test("erase-screen CSI [0-2]J splits after the sequence; 3J (clear scrollback) and other CSIs pass through unchanged")
    func splitsAfterEraseDisplay() {
        for erase in ["\(esc)[J", "\(esc)[0J", "\(esc)[2J"] {
            var scanner = CommandMarkScanner()
            #expect(scanner.split(Array("a\(erase)b".utf8))
                    == [.bytes(Array("a".utf8)), .bytes(Array(erase.utf8)), .eraseDisplay, .bytes(Array("b".utf8))])
        }
        var scanner = CommandMarkScanner()
        let other = "\(esc)[3J\(esc)[2K\(esc)[H"
        #expect(scanner.split(Array(other.utf8)) == [.bytes(Array(other.utf8))])
        // A half `ESC [` across chunks is kept for the next batch.
        var split = CommandMarkScanner()
        #expect(split.split(Array("x\(esc)[".utf8)) == [.bytes(Array("x".utf8))])
        #expect(split.split(Array("J".utf8)) == [.bytes(Array("\(esc)[J".utf8)), .eraseDisplay])
    }

    @Test("a sequence starting with ESC but not 133 is not swallowed")
    func otherEscapesPassThrough() {
        var scanner = CommandMarkScanner()
        let text = "\(esc)[31mred\(esc)]0;title\u{07}"
        #expect(scanner.split(Array(text.utf8)) == [.bytes(Array(text.utf8))])
    }

    // MARK: - Run through a real SwiftTerm

    final class NullDelegate: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private func run(_ text: String, rows: Int = 10, now: Date = Date()) -> (CommandMarks, Terminal) {
        let delegate = NullDelegate()
        var options = TerminalOptions.default
        options.cols = 40; options.rows = rows
        let terminal = Terminal(delegate: delegate, options: options)
        let marks = CommandMarks()
        marks.feed(Array(text.utf8), into: terminal, feed: { terminal.feed(byteArray: $0) }, now: now)
        marks.recompute(terminal)
        withExtendedLifetime(delegate) {}
        return (marks, terminal)
    }

    /// Same order as the zsh hook in `docs/shell-integration.md`: before the prompt `D;code` then `A`, after Enter `C`.
    private func command(_ line: String, output: [String], code: Int) -> String {
        osc("A") + "$ \(line)\r\n" + osc("C") + output.map { "\($0)\r\n" }.joined() + osc("D;\(code)")
    }

    @Test("success = one dot on the prompt row; failure = a red bar from the prompt row through the end of the output; the last prompt has no mark")
    func marksForCommands() {
        let text = command("true", output: [], code: 0)
            + command("false", output: ["e1", "e2"], code: 1)
            + osc("A") + "$ "
        let (marks, _) = run(text)
        #expect(marks.visible.map(\.kind) == [.success, .failure])
        #expect(marks.visible[0].row == 0 && marks.visible[0].span == 1)
        #expect(marks.visible[1].row == 1 && marks.visible[1].span == 3, "prompt 1 row + output 2 rows")
    }

    /// Regression (user report, 2026-11-11): after `clear` (tmux-256color: `ESC[H ESC[J ESC[3J`) the old prompt row
    /// was erased, but SwiftTerm's row mark was still there, leaving the command band and dot on an empty row.
    @Test("after clear: the erased old prompt row no longer has a dot or command band, the new prompt is as usual")
    func clearDropsStaleMarks() {
        let before = command("true", output: ["o1"], code: 0)
            + command("false", output: ["e1"], code: 1)
            + osc("A") + "$ clear\r\n" + osc("C")
        let (stale, _) = run(before)
        #expect(stale.visible.count == 3, "premise: there are marks for three commands before clearing the screen")
        let (marks, _) = run(before + "\(esc)[H\(esc)[J\(esc)[3J" + osc("D;0") + osc("A") + "$ ")
        #expect(marks.visible.isEmpty)
        #expect(marks.bands.isEmpty, "only the prompt being edited is left, it draws no band")
        // Run another after clearing the screen: the new command has a dot as usual, also on a row that was erased before.
        let (after, _) = run(before + "\(esc)[H\(esc)[J\(esc)[3J" + osc("D;0")
                             + command("ls", output: ["f"], code: 0) + osc("A") + "$ ")
        #expect(after.visible.map(\.kind) == [.success])
        #expect(after.visible.first?.row == 0)
        #expect(after.bands.map(\.row) == [0])
    }

    @Test("Ctrl-C (130) counts as success; seen C but not yet D = running")
    func interruptAndRunning() {
        let text = command("sleep 9", output: ["^C"], code: 130)
            + osc("A") + "$ sleep 3\r\n" + osc("C")
        let (marks, _) = run(text)
        #expect(marks.visible.map(\.kind) == [.success, .running])
        #expect(marks.visible[0].tooltip.contains("Interrupted"))
    }

    @Test("output of a failed command scrolls off the top of the visible area: the red bar continues from row 0")
    func failureContinuesFromAbove() {
        let text = command("make", output: (1...12).map { "line \($0)" }, code: 2) + osc("A") + "$ "
        let (marks, _) = run(text, rows: 5)
        #expect(marks.visible.first?.kind == .failure)
        #expect(marks.visible.first?.row == 0)
    }

    @Test("duration is wall clock from C to D")
    func durationTooltip() {
        #expect(CommandMarks.duration(0.25) == "250 ms")
        #expect(CommandMarks.duration(3.42) == "3.4 s")
        #expect(CommandMarks.duration(125) == "2 min 5 s")
    }
}
