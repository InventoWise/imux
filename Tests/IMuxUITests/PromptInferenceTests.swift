import Foundation
import SwiftTerm
import Testing
@testable import IMuxUI

/// Restored history has no OSC 133: recognize prompt lines by the shape of the live prompt (`PromptInference.swift`).
@Suite("Restored history: recognize command lines by prompt shape")
@MainActor
struct PromptInferenceTests {
    final class NullDelegate: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private func terminal(_ text: String, cols: Int = 40) -> (Terminal, NullDelegate) {
        let delegate = NullDelegate()
        var options = TerminalOptions.default
        options.cols = cols; options.rows = 10
        let terminal = Terminal(delegate: delegate, options: options)
        terminal.feed(byteArray: Array(text.utf8))
        return (terminal, delegate)
    }

    @Test("Learn: leading segment + terminator; not learned when only a terminator, a too-short lead, or a letter terminator")
    func learn() throws {
        let pattern = try #require(PromptPattern(promptText: "tester@mac app-api % "))
        #expect(pattern == PromptPattern(promptText: "tester@mac ~ % "))
        #expect(pattern.head == "tester@mac" && pattern.tail == "%")
        #expect(PromptPattern(promptText: "$ ") == nil)
        #expect(PromptPattern(promptText: "~ % ") == nil)
        #expect(PromptPattern(promptText: "hello world ") == nil)
    }

    @Test("Recognize: directory may vary; with a command or an empty Enter both match; output lines don't")
    func match() throws {
        let pattern = try #require(PromptPattern(promptText: "tester@mac ~ % "))
        #expect(pattern.matches("tester@mac shop % ls"))
        #expect(pattern.matches("tester@mac app-api % cd /Users/tester/Projects"))
        #expect(pattern.matches("tester@mac ~ %"))
        #expect(!pattern.matches("tester@mac.local is up"))
        #expect(!pattern.matches("AGENTS.md    drizzle.config.ts"))
        #expect(!pattern.matches("ubuntu@mx:~$ logout"))
    }

    @Test("Learn from the live prompt: take the prompt cells' text (excluding input)")
    func liveText() {
        let (terminal, delegate) = terminal("\u{1B}]133;A;cl=m\u{07}tester@mac api % \u{1B}]133;B\u{07}ls")
        #expect(PromptPattern.liveText(in: terminal) == "tester@mac api % ")
        withExtendedLifetime(delegate) {}
    }

    @Test("History without marks: a prompt line is a first line, its wraps are continuation lines, output lines are nil")
    func rowKinds() throws {
        let pattern = try #require(PromptPattern(promptText: "tester@mac ~ % "))
        let long = String(repeating: "x", count: 30)   // 40 columns: wraps into two lines
        let (terminal, delegate) = terminal(
            "tester@mac api % ls\r\nAGENTS.md  docs\r\ntester@mac api % echo \(long)\r\n\(long)\r\n")
        let kinds = PromptPattern.rowKinds(in: terminal, top: 0, rows: 6, pattern: pattern)
        #expect(kinds == [.initial, nil, .initial, .continuation, nil, nil])
        #expect(PromptPattern.rowKinds(in: terminal, top: 0, rows: 6, pattern: nil).allSatisfy { $0 == nil })
        withExtendedLifetime(delegate) {}
    }

    @Test("Command band: one pane learns the shape, another just-restored pane without any marks also draws the band")
    func bandsOnRestoredHistory() {
        let saved = PromptPattern.shared
        defer { PromptPattern.shared = saved }
        PromptPattern.shared = nil
        // Pane with the hook: emits a live prompt and learns the shape.
        let (live, d1) = terminal("")
        let liveMarks = CommandMarks()
        liveMarks.feed(Array("\u{1B}]133;A;cl=m\u{07}tester@mac ~ % \u{1B}]133;B\u{07}".utf8),
                       into: live, feed: { live.feed(byteArray: $0) })
        liveMarks.recompute(live)
        #expect(PromptPattern.shared?.head == "tester@mac")
        // Restored pane: plain text from capture-pane.
        let (restored, d2) = terminal("tester@mac api % ls\r\nAGENTS.md  docs\r\ntester@mac api % cd ..\r\n")
        let marks = CommandMarks()
        marks.recompute(restored)
        #expect(marks.bands == [CommandBand(row: 0, span: 1, failed: false), CommandBand(row: 2, span: 1, failed: false)])
        withExtendedLifetime((d1, d2)) {}
    }
}
