import AppKit
import TmuxCore

/// Pane-level shortcuts.
///
/// Parsing and execution are separate: this is a **pure function**, input is modifier keys + character + keyCode,
/// output is "what to do". The real event-dispatch half (local monitor, first-responder checks)
/// is wired by `ContentView`, which needs a real window to run, whereas the key mapping itself does not.
///
/// Why an `NSEvent` local monitor rather than SwiftUI's `.keyboardShortcut`:
/// the same harness measured that `.keyboardShortcut` on a hidden (zero size + opacity 0) button
/// **never fires** within an 800ms observation window, while visible buttons and local monitors both work.
/// The measurement record for hidden buttons not firing was originally in TabBarView's header comment; that file was deleted with spec 2026-10-15, and the conclusion is kept here.
public enum PaneShortcut: Equatable, Sendable {
    case split(SplitDirection)
    case moveFocus(PaneDirection)
    /// Manually open the port forensics panel (Cmd+Shift+P). The part auto-detection misses (unknown port,
    /// or the user wants to check a port that has not errored yet) enters from here.
    case inspectPort
    /// Open ⇧⌘K quick launch (command book, spec §8.1).
    case quickLaunch
    /// ⇧⌘R: toggle the main area between the runbook and the terminal (spec 2026-10-22-imux-runbook-main-view-design).
    case toggleRunbook
    /// ⇧⌘↩: zoom / restore the focused pane (same key as iTerm2 "Maximize Active Pane").
    case toggleZoom
    /// ⌘W: close the split pane that has focus; do not close when only one pane remains (see `CloseTarget`).
    case closeFocused
    /// ⌘T: create a session and switch to it (spec 2026-10-15 §4; formerly "new group").
    case newSession
    /// ⌘O: pick a folder and create a session there (the conventional key for macOS "Open…"). ⌘ combos never reach the terminal anyway, so they do not steal the shell's keys.
    case newSessionInFolder
    /// ⌘F: focus the block title bar's terminal search field (`TerminalSearch`). ⌘ combos do not reach the terminal, so they do not steal the shell's keys.
    case findInTerminal
    /// ⌘1–9: the nth session in the sidebar.
    case selectSession(Int)
    /// ⌃Tab / ⌃⇧Tab: switch sessions in sidebar order.
    case cycleSession(Int)
    /// ⇧⌘] / ⇧⌘[: the next / previous window of the current session.
    case cycleWindow(Int)

    /// Arrow-key keyCodes. Use keyCode rather than characters: arrow keys produce
    /// private-use-area Unicode (`NSLeftArrowFunctionKey` etc.), which is even less stable with modifiers,
    /// while keyCode is at the hardware level. Same for the Tab key.
    private enum Key {
        static let left: UInt16 = 123
        static let right: UInt16 = 124
        static let down: UInt16 = 125
        static let up: UInt16 = 126
        static let returnKey: UInt16 = 36
        static let keypadEnter: UInt16 = 76
        static let tab: UInt16 = 48
        static let leftBracket: UInt16 = 33
        static let rightBracket: UInt16 = 30
    }

    /// Decisions look at only these four keys.
    ///
    /// **Do not use `.deviceIndependentFlagsMask`**: it also includes `.capsLock`,
    /// `.numericPad` and `.function`, and all three make an equality comparison fail:
    /// - with caps lock on, `flags == .command` simply does not hold, and Cmd+D stops working;
    /// - macOS arrow keys **always carry** `.numericPad` and `.function`, so
    ///   `flags == [.command, .option]` **never matches** on real hardware:
    ///   this one was only found after writing the test; it cannot be seen by just reading the code.
    static let meaningfulModifiers: NSEvent.ModifierFlags =
        [.command, .option, .control, .shift]

    public static func parse(modifiers: NSEvent.ModifierFlags,
                             characters: String?,
                             keyCode: UInt16) -> PaneShortcut? {
        let flags = modifiers.intersection(Self.meaningfulModifiers)

        // Cmd+D / Cmd+Shift+D. Use iTerm2's key bindings, but **not its naming**:
        // its "Split Vertically" means a left-right split, an ambiguity that has fooled too many people.
        if flags == .command || flags == [.command, .shift] {
            // Shift turns the character into uppercase "D": `charactersIgnoringModifiers`
            // ignores things like Cmd/Opt but not Shift, so the comparison must be case-insensitive.
            if characters?.lowercased() == "d" {
                return .split(flags.contains(.shift) ? .down : .right)
            }
        }

        // ⇧⌘K: quick launch. Shift turns the character uppercase, so compare case-insensitively (same as Cmd+Shift+D).
        if flags == [.command, .shift], characters?.lowercased() == "k" {
            return .quickLaunch
        }

        if flags == .command, let characters {
            switch characters.lowercased() {
            case "w": return .closeFocused
            case "t": return .newSession
            case "o": return .newSessionInFolder
            case "f": return .findInTerminal
            default:
                if characters.count == 1, let n = Int(characters), (1...9).contains(n) {
                    return .selectSession(n)
                }
            }
        }
        // Use keyCode for the brackets and Tab: ⇧ turns "[" into "{", and the character differs across layouts.
        if flags == [.command, .shift] {
            if keyCode == Key.rightBracket { return .cycleWindow(1) }
            if keyCode == Key.leftBracket { return .cycleWindow(-1) }
        }
        if keyCode == Key.tab {
            if flags == .control { return .cycleSession(1) }
            if flags == [.control, .shift] { return .cycleSession(-1) }
        }

        // Cmd+Shift+P: manually open the port forensics panel.
        if flags == [.command, .shift], characters?.lowercased() == "p" {
            return .inspectPort
        }
        if flags == [.command, .shift], characters?.lowercased() == "r" {
            return .toggleRunbook
        }

        // ⇧⌘↩. Use keyCode: Return's character is "\r", and the keypad Enter is another, keyCode recognizes both.
        if flags == [.command, .shift], keyCode == Key.returnKey || keyCode == Key.keypadEnter {
            return .toggleZoom
        }

        guard flags == [.command, .option] else { return nil }
        switch keyCode {
        case Key.left: return .moveFocus(.left)
        case Key.right: return .moveFocus(.right)
        case Key.up: return .moveFocus(.up)
        case Key.down: return .moveFocus(.down)
        default: return nil
        }
    }
}
