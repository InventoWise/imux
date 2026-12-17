import Foundation

public enum TerminalKey: Sendable, Equatable {
    case enter, escape, tab, backspace, delete
    case up, down, left, right
    case home, end, pageUp, pageDown
    case function(Int)
    case control(Character)
    case shiftEnter

    /// Key names for tmux `send-keys`.
    public var tmuxName: String {
        switch self {
        case .enter:      return "Enter"
        case .escape:     return "Escape"
        case .tab:        return "Tab"
        case .backspace:  return "BSpace"
        case .delete:     return "DC"
        case .up:         return "Up"
        case .down:       return "Down"
        case .left:       return "Left"
        case .right:      return "Right"
        case .home:       return "Home"
        case .end:        return "End"
        case .pageUp:     return "PageUp"
        case .pageDown:   return "PageDown"
        case .function(let n): return "F\(n)"
        case .control(let c):  return "C-\(c.lowercased())"
        // Note: do not bypass keyCommand and send with this name directly — tmux encodes S-Enter
        // as 0a, which Claude Code in kitty mode treats as submit (measured in T7 acceptance).
        case .shiftEnter:      return "S-Enter"
        }
    }
}

public enum TmuxInput {
    /// Literal text always uses hex. In tmux's command syntax `;`, quotes and braces all have meaning,
    /// and hand-written escaping cannot be exhaustive; hex trades 3x the bytes for a whole class of bugs.
    public static func textCommand(_ text: String, pane: String) -> String {
        "send-keys -H -t \(pane) " + TmuxEscaping.hexBytes(text).joined(separator: " ")
    }

    /// Named keys are encoded by tmux according to the pane's current mode (e.g. the difference of arrow keys under DECCKM).
    ///
    /// Exception: Shift+Enter does not use a named key. tmux encodes `S-Enter` as `0a`, and Claude Code in kitty mode
    /// treats `0a` as **submit** (measured on a live instance in T7 acceptance). ESC-CR is
    /// the Shift+Enter binding of Claude Code's own terminal-setup, and inserts a newline in both legacy and kitty modes.
    public static func keyCommand(_ key: TerminalKey, pane: String) -> String {
        if case .shiftEnter = key {
            return rawCommand([0x1B, 0x0D], pane: pane)
        }
        return "send-keys -t \(pane) \(key.tmuxName)"
    }

    /// Paste does not use send-keys: `-p` lets tmux decide the wrapping by whether the application enabled bracketed paste,
    /// `-d` deletes the buffer after use.
    public static func pasteCommands(_ text: String, pane: String) -> [String] {
        [
            "set-buffer -b imux-paste -- \"\(shellEscape(text))\"",
            "paste-buffer -p -d -b imux-paste -t \(pane)",
        ]
    }

    /// Send an arbitrary byte sequence as a send-keys -H command (mouse sequences, extended keys, etc. go through here).
    public static func rawCommand(_ bytes: [UInt8], pane: String) -> String {
        "send-keys -H -t \(pane) " + bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    /// Format-layer escaping: write `#` as `##`.
    ///
    /// A string argument of tmux goes through **two layers** of processing, each with its own escaping, and neither can be omitted:
    /// 1. command-string parsing (quotes / backslash / `$`) — handled by `shellEscape`;
    /// 2. for some commands, **format expansion runs again** after the argument is received. `rename-window` is one of them
    ///    (it hands the name to `format_single`), so `#{...}` is replaced with something else and
    ///    `#(...)` **runs a shell command** — a tab named `#(rm -rf ~)` would be
    ///    arbitrary command execution. Measured: after `rename-window` to `#(echo PWNED)` the name became an empty string
    ///    and the command really ran; `#{session_name}` turned into the session name.
    ///
    /// Deliberately **not** merged into `shellEscape`: the other caller of the latter is `pasteCommands`,
    /// and `set-buffer` does no format expansion — escaping `#` there would turn every `#` in the pasted text
    /// into `##`. The two layers are two separate things; write them separately.
    ///
    /// The **general** correct order for two layers is "first add the inner layer (the one expanded later), then the outer": characters introduced by
    /// the outer escaping are consumed by the outer layer itself and should not be seen by the inner one. This case happens to commute
    /// (`formatEscape` only produces `#`, `shellEscape` only produces `\ " $`, and neither produces the
    /// metacharacters of the other), but do not take "commutes" as a rule — the next two-layer scenario may not.
    public static func formatEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "#", with: "##")
    }

    /// Escaping for the command-string parsing layer; the result may only be placed inside tmux **double quotes**.
    ///
    /// Newlines and carriage returns must be escaped: control mode reads commands line by line, and a raw LF would split one command into two,
    /// the second half being run as a separate tmux command, and the number of reply blocks no longer matches (measured: an empty line makes tmux
    /// `%exit` directly). tmux double quotes understand `\n` / `\r` (measured on 3.6a), so escape rather than delete,
    /// so that pasted multi-line text arrives intact. Note that Swift's `"\r\n"` is **one** Character
    /// and needs its own branch, otherwise it falls into default and is written as-is.
    public static func shellEscape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count + 8)
        for ch in text {
            switch ch {
            case "\\": out += #"\\"#
            case "\"": out += #"\""#
            case "$":  out += #"\$"#
            case "\n": out += #"\n"#
            case "\r": out += #"\r"#
            case "\r\n": out += #"\r\n"#
            default:   out.append(ch)
            }
        }
        return out
    }
}
