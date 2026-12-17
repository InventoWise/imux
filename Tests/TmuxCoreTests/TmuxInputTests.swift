import Foundation
import Testing
@testable import TmuxCore

@Suite("Input encoding")
struct TmuxInputTests {
    /// Text is always sent as hexadecimal bytes via `send-keys -H` (the hex encoding is provided by `TmuxEscaping.hexBytes`).
    /// The whole reason for -H rather than -l: semicolons, quotes, backslashes and braces all have meaning in tmux's command syntax.
    @Test("Text is hex-encoded, neutralizing tmux command syntax", arguments: [
        ("hi", "68 69"),
        // A semicolon is a separator in tmux command syntax — exactly why -H is used.
        (";", "3b"), ("\"", "22"), ("\\", "5c"),
        // Braces are neutralized too.
        ("{}", "7b 7d"),
        // Unicode is encoded as UTF-8 bytes.
        ("你", "e4 bd a0"), ("🎉", "f0 9f 8e 89"),
    ])
    func hexEncodingNeutralisesTmuxSyntax(input: String, hex: String) {
        #expect(TmuxInput.textCommand(input, pane: "%0") == "send-keys -H -t %0 \(hex)")
    }

    /// Named keys are left to tmux to encode per the pane's current mode (e.g. DECCKM); the client does not assemble sequences itself.
    @Test("Named keys")
    func namedKeys() {
        #expect(TmuxInput.keyCommand(.enter, pane: "%1") == "send-keys -t %1 Enter")
        #expect(TmuxInput.keyCommand(.up, pane: "%1") == "send-keys -t %1 Up")
        #expect(TmuxInput.keyCommand(.control("c"), pane: "%1") == "send-keys -t %1 C-c")
        #expect(TmuxInput.keyCommand(.control("C"), pane: "%1") == "send-keys -t %1 C-c")
        #expect(TmuxInput.keyCommand(.function(5), pane: "%1") == "send-keys -t %1 F5")
        #expect(TmuxInput.keyCommand(.escape, pane: "%1") == "send-keys -t %1 Escape")
        #expect(TmuxInput.keyCommand(.pageUp, pane: "%1") == "send-keys -t %1 PageUp")
    }

    /// Shift+Enter **must not** go through a named key: tmux encodes `S-Enter` as `0a`,
    /// and Claude Code in kitty mode treats `0a` as **submit** (measured on a live instance, 2026-08-12).
    /// ESC-CR (`1b 0d`) is the binding that Claude Code's own terminal-setup gives Shift+Enter,
    /// and inserts a newline in both legacy and kitty modes (the latter also measured).
    @Test("Shift+Enter is encoded as the raw ESC-CR bytes")
    func shiftEnterEncodesAsEscCr() {
        #expect(TmuxInput.keyCommand(.shiftEnter, pane: "%1") == "send-keys -H -t %1 1b 0d")
    }

    /// Paste goes through the buffer channel; -p lets tmux decide whether to add the bracketed paste wrapper.
    @Test("Paste goes through the buffer channel")
    func pasteUsesBufferChannel() {
        let commands = TmuxInput.pasteCommands("a\nb", pane: "%2")
        #expect(commands.count == 2)
        #expect(commands[0].hasPrefix("set-buffer -b imux-paste -- "), "got: \(commands[0])")
        #expect(commands[1] == "paste-buffer -p -d -b imux-paste -t %2")
    }

    @Test("Paste escapes embedded quotes and backslashes")
    func pasteEscapesEmbeddedQuotesAndBackslashes() {
        let commands = TmuxInput.pasteCommands("say \"hi\" \\ now", pane: "%0")
        #expect(commands[0].contains(#"\"hi\""#), "quote not escaped: \(commands[0])")
        #expect(commands[0].contains(#"\\"#), "backslash not escaped: \(commands[0])")
    }

    /// A newline must not go into the command as is: control mode reads commands line by line, and one LF splits a command into two,
    /// the second half being run as a separate tmux command, so the number of reply blocks no longer matches (measured: an empty line directly makes
    /// tmux `%exit`). tmux double-quoted strings understand `\n` / `\r` (measured on 3.6a: `set-buffer -- "a\nb"`
    /// gives a real newline), so escape rather than delete — pasted multi-line text must arrive intact.
    @Test("Newline and carriage return are escaped to \\n / \\r inside tmux double quotes")
    func shellEscapeEscapesLineBreaks() {
        #expect(TmuxInput.shellEscape("a\nb\rc") == #"a\nb\rc"#)
        let commands = TmuxInput.pasteCommands("line1\nline2", pane: "%0")
        #expect(!commands[0].contains("\n"), "the paste command must not contain a real newline: \(commands[0])")
    }

}
