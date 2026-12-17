import Foundation
import SwiftTerm
import Testing
@testable import IMuxUI

/// spec 2026-10-16-imux-command-bands-design.md: command bands, pinned top row.
/// Feeds a real SwiftTerm `Terminal` (headless), byte order follows the zsh hook in `docs/shell-integration.md`
/// (measured raw output: `D;code` `A` prompt `B` input `\r\n` `C` output).
@Suite("command bands: background color, separators, pinned row")
@MainActor
struct CommandBandsTests {
    private let esc = "\u{1B}"
    private func osc(_ body: String) -> String { "\(esc)]133;\(body)\u{07}" }

    final class NullDelegate: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private func run(_ text: String, rows: Int = 10) -> CommandMarks {
        let delegate = NullDelegate()
        var options = TerminalOptions.default
        options.cols = 40; options.rows = rows
        let terminal = Terminal(delegate: delegate, options: options)
        let marks = CommandMarks()
        marks.feed(Array(text.utf8), into: terminal, feed: { terminal.feed(byteArray: $0) })
        marks.recompute(terminal)
        withExtendedLifetime(delegate) {}
        return marks
    }

    /// `withB: false` = old hook (does not send `B`).
    private func command(_ line: String, output: [String], code: Int, withB: Bool = true) -> String {
        osc("A") + "$ " + (withB ? osc("B") : "") + "\(line)\r\n" + osc("C")
            + output.map { "\($0)\r\n" }.joined() + osc("D;\(code)")
    }

    @Test("one band per prompt row; a failed command's band is red; a prompt being edited (no Enter yet) has no band")
    func bandsPerPrompt() {
        let text = command("true", output: ["ok"], code: 0)
            + command("false", output: [], code: 1)
            + osc("A") + "$ " + osc("B")
        let marks = run(text)
        #expect(marks.bands == [
            CommandBand(row: 0, span: 1, failed: false),
            CommandBand(row: 2, span: 1, failed: true),
        ])
    }

    @Test("Ctrl-C (130) band is not red, consistent with the status bar")
    func interruptIsNotFailure() {
        let marks = run(command("sleep 9", output: ["^C"], code: 130) + osc("A") + "$ ")
        #expect(marks.bands.first?.failed == false)
    }

    @Test("multi-line prompt: the two rows join into one band")
    func multiLinePrompt() {
        let text = osc("A") + "~/mux main\r\n$ " + osc("B") + "ls\r\n" + osc("C") + "a\r\n" + osc("D;0")
            + osc("A") + "~/mux main\r\n$ " + osc("B")
        let marks = run(text)
        #expect(marks.bands.map(\.row) == [0])
        #expect(marks.bands.map(\.span) == [2])
    }

    @Test("wrapped input: the wrapped rows are in the band too")
    func wrappedInput() {
        let long = String(repeating: "x", count: 50)  // 40 columns: wraps into two rows
        let marks = run(command("echo \(long)", output: ["done"], code: 0) + osc("A") + "$ ")
        #expect(marks.bands.first == CommandBand(row: 0, span: 2, failed: false))
    }

    @Test("bands are drawn without B (old hook) too")
    func bandsWithoutB() {
        #expect(!run(command("ls", output: [], code: 0, withB: false)).bands.isEmpty)
    }

    @Test("prompt scrolled off the top: pinned row shows the command and status; no pinned row while the prompt is visible")
    func stickyWhenPromptScrolledOff() {
        let text = command("make", output: (1...12).map { "line \($0)" }, code: 2)
        let marks = run(text, rows: 5)
        #expect(marks.sticky?.text == "make")
        #expect(marks.sticky?.kind == .failure)
        #expect(marks.sticky?.detail.contains("Exit code 2") == true)

        let short = run(command("ls", output: ["a"], code: 0))
        #expect(short.sticky == nil)
    }

    @Test("without B: pinned row falls back to the text of the whole prompt row")
    func stickyWithoutB() {
        let text = command("make", output: (1...12).map { "line \($0)" }, code: 0, withB: false)
        #expect(run(text, rows: 5).sticky?.text == "$ make")
    }

    @Test("pane without OSC 133: draws nothing")
    func nothingWithoutShellIntegration() {
        let marks = run((1...20).map { "line \($0)\r\n" }.joined(), rows: 5)
        #expect(marks.bands.isEmpty && marks.sticky == nil)
    }
}
