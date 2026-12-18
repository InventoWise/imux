import AppKit
import Foundation

/// The context menu of file browser rows: grouped by function, with commands sent into the focused pane to execute. The terminal area's context menu (`TerminalMenu`) reuses its
/// directory command group, copy path and "Show in Finder".
///
/// - Directory: cd / ls / ls -la / ls -lh (when it is the terminal's own directory there is no cd, and ls takes no arguments)
/// - Text file: view (cat / less / head / tail -f), edit (nano / vim / open)
/// - Other file: open (handed to the default app)
/// - All: copy relative / absolute path (`PathMenu`, the same group as the path bar), Show in Finder
/// Each item carries an SF Symbol (owner decision, 2026-10-26).
enum FileCommands {
    /// A command to send into the terminal; `run` is left to the caller to decide how to send (executed only in an idle shell, see `ContentView`).
    static func items(path: String, isDirectory: Bool, isText: Bool,
                      terminalCwd: String?, sessionPath: String?,
                      run: @escaping (String) -> Void) -> [BlockMenuItem] {
        var groups = commandGroups(path: path, isDirectory: isDirectory, isText: isText,
                                   terminalCwd: terminalCwd, run: run)
        groups.append(PathMenu.items(path: path, base: sessionPath))
        groups.append([showInFinder(path)])
        return Array(groups.joined(separator: [BlockMenuItem.separator]))
    }

    /// The groups of commands sent into the terminal. With `enabled` = false they are still listed, grayed out (terminal right-click: the foreground is not an idle shell).
    static func commandGroups(path: String, isDirectory: Bool, isText: Bool, terminalCwd: String?,
                              enabled: Bool = true, run: @escaping (String) -> Void) -> [[BlockMenuItem]] {
        let arg = argument(path, cwd: terminalCwd)
        func command(_ title: String, _ icon: String, _ text: String) -> BlockMenuItem {
            BlockMenuItem(title: title, enabled: enabled, icon: icon) { run(text) }
        }
        guard isDirectory else {
            let open = command(L10n.tr("Open with Default App", comment: "File menu"), "arrow.up.forward.app", "open \(arg)")
            guard isText else { return [[open]] }
            return [
                [command("cat", "doc.text", "cat \(arg)"),
                 command("less", "doc.text.magnifyingglass", "less \(arg)"),
                 command("head -n 50", "text.line.first.and.arrowtriangle.forward", "head -n 50 \(arg)"),
                 command(L10n.tr("tail -f (follow)", comment: "File menu"), "text.line.last.and.arrowtriangle.forward", "tail -f \(arg)")],
                [command("nano", "pencil", "nano \(arg)"),
                 command("vim", "chevron.left.forwardslash.chevron.right", "vim \(arg)"),
                 open],
            ]
        }
        // It is the terminal's own directory: cd is meaningless and ls need not write `.`.
        let here = arg == "."
        let target = here ? "" : " " + arg
        var group = here ? [] : [command(L10n.tr("cd Here", comment: "File menu"), "arrow.right.to.line", "cd \(arg)")]
        group += [
            command("ls", "list.bullet", "ls\(target)"),
            command(L10n.tr("ls -la (hidden files, details)", comment: "File menu"), "eye", "ls -la\(target)"),
            command(L10n.tr("ls -lh (readable sizes)", comment: "File menu"), "list.bullet.rectangle", "ls -lh\(target)"),
        ]
        return [group]
    }

    /// SF Symbol for "Show in Finder". `finder` is missing on macOS 15 (CI runner 15.8.3:
    /// `NSImage(systemSymbolName: "finder")` is nil) but present on 26, so fall back to a symbol
    /// that exists back to macOS 14, the deployment target. `folder` itself is taken by the
    /// adjacent "Copy Folder" item in the runbook row menu.
    static let finderIcon: String =
        NSImage(systemSymbolName: "finder", accessibilityDescription: nil) != nil ? "finder" : "folder.circle"

    static func showInFinder(_ path: String) -> BlockMenuItem {
        BlockMenuItem(title: L10n.tr("Show in Finder", comment: "File menu"), icon: finderIcon) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }

    /// Whether two paths are the same directory (used by the `.` row to judge "Terminal's current folder"). `nil` does not equal any directory.
    static func isSameDirectory(_ a: String, _ b: String?) -> Bool {
        guard let b else { return false }
        return URL(fileURLWithPath: a).standardized.path == URL(fileURLWithPath: b).standardized.path
    }

    /// The path in a command: when under the terminal cwd write a relative path (`cat CLAUDE.md` rather than a long string),
    /// when it is the cwd itself write `.`, otherwise an absolute path. Always quoted by shell rules.
    static func argument(_ path: String, cwd: String?) -> String {
        let standard = URL(fileURLWithPath: path).standardized.path
        if let cwd {
            let base = URL(fileURLWithPath: cwd).standardized.path
            if standard == base { return "." }
            let prefix = base.hasSuffix("/") ? base : base + "/"
            if standard.hasPrefix(prefix) {
                let relative = String(standard.dropFirst(prefix.count))
                // A name starting with `-` would be taken by the command as an option (`cat -n` is not reading the file -n): prefix `./`.
                return quote(relative.hasPrefix("-") ? "./" + relative : relative)
            }
        }
        return quote(standard)
    }

    /// Shell quoting: as is when only safe characters, otherwise the whole thing in single quotes, with an inner `'` written as `'\''`.
    ///
    /// When the name has control characters (newline, Ctrl-U and the like, legal in file names), use `$'…'` instead and write them as `\xHH`:
    /// the command is typed into the line editor as keystrokes, and single quotes only govern shell parsing, not keystrokes — a raw newline would execute half a command
    /// early, and Ctrl-U would wipe what has already been typed. `=` is not in the safe set: zsh expands a leading `=cmd` into a path.
    static func quote(_ text: String) -> String {
        let safe = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./+,:@%")
        if !text.isEmpty, text.unicodeScalars.allSatisfy(safe.contains) { return text }
        let hasControl = text.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || $0.value == 0x7F
        }
        guard hasControl else {
            return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        var body = ""
        for scalar in text.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                body += String(format: "\\x%02X", scalar.value)
            } else if CharacterSet.controlCharacters.contains(scalar) {
                // Other control characters (C1, format characters) likewise must not enter the terminal raw: written as \xHH byte by byte in UTF-8.
                body += String(scalar).utf8.map { String(format: "\\x%02X", $0) }.joined()
            } else if scalar == "\\" || scalar == "'" {
                body += "\\" + String(scalar)
            } else {
                body.unicodeScalars.append(scalar)
            }
        }
        return "$'" + body + "'"
    }
}
