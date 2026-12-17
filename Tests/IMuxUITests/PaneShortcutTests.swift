import AppKit
import Testing
@testable import IMuxUI
@testable import TmuxCore

@Suite("pane shortcut parsing")
struct PaneShortcutTests {
    private func parse(_ flags: NSEvent.ModifierFlags,
                       _ characters: String? = nil,
                       keyCode: UInt16 = 0) -> PaneShortcut? {
        PaneShortcut.parse(modifiers: flags, characters: characters, keyCode: keyCode)
    }

    @Test("Cmd+D splits right")
    func commandDSplitsRight() {
        #expect(parse(.command, "d") == .split(.right))
    }

    /// Shift turns characters uppercase — `charactersIgnoringModifiers` ignores Cmd/Opt
    /// but **does not ignore Shift**. Written as `== "d"` this would never fire.
    @Test("Cmd+Shift+D splits down, and recognizes the uppercase character")
    func commandShiftDSplitsDown() {
        #expect(parse([.command, .shift], "D") == .split(.down))
        #expect(parse([.command, .shift], "d") == .split(.down), "lowercase should be recognized too")
    }

    @Test("Cmd+Opt+arrow keys move focus", arguments: [
        (UInt16(123), PaneDirection.left),
        (UInt16(124), PaneDirection.right),
        (UInt16(125), PaneDirection.down),
        (UInt16(126), PaneDirection.up),
    ])
    func commandOptionArrowsMoveFocus(keyCode: UInt16, direction: PaneDirection) {
        #expect(parse([.command, .option], keyCode: keyCode) == .moveFocus(direction))
    }

    @Test("⌘W / ⌘T / ⌘O / ⌘1–9 / ⌃Tab / ⇧⌘[ ] belong to PaneShortcut")
    func claimsNavigationShortcuts() {
        #expect(parse(.command, "w") == .closeFocused)
        #expect(parse(.command, "t") == .newSession)
        #expect(parse(.command, "o") == .newSessionInFolder)
        #expect(parse(.command, "f") == .findInTerminal)
        #expect(parse(.control, "f") == nil, "⌃F is cursor-right in the terminal")
        #expect(parse([.command, .shift], "O") == nil, "⇧⌘O is not defined")
        #expect(parse(.control, "o") == nil, "⌃O is input in the terminal")
        #expect(parse(.command, "1") == .selectSession(1))
        #expect(parse(.command, "9") == .selectSession(9))
        #expect(parse(.command, "0") == nil, "⌘0 is not defined")
        #expect(parse(.control, keyCode: 48) == .cycleSession(1))
        #expect(parse([.control, .shift], keyCode: 48) == .cycleSession(-1))
        #expect(parse([.command, .shift], "}", keyCode: 30) == .cycleWindow(1))
        #expect(parse([.command, .shift], "{", keyCode: 33) == .cycleWindow(-1))
        #expect(parse(.command, "[", keyCode: 33) == nil, "⌘[ is not ours")
    }

    /// Must not eat other people's key bindings. A bare arrow key is what the terminal uses itself (vim relies on it entirely).
    @Test("does not claim other people's key bindings")
    func doesNotClaimOtherShortcuts() {
        #expect(parse([], keyCode: 124) == nil, "a bare arrow key must be handed to the terminal")
        #expect(parse(.command, keyCode: 124) == nil, "an arrow key with only Cmd is not ours")
        #expect(parse(.option, keyCode: 124) == nil)
        #expect(parse([.command, .option], "d") == nil, "Cmd+Opt+D is not defined")
        // A bare K and ⌥K are ordinary input in the terminal; the ⌘K jump panel was deleted on 2026-10-28, and ⌘K is no longer claimed either.
        #expect(parse([], "k", keyCode: 40) == nil, "a bare K must be handed to the terminal")
        #expect(parse(.option, "k", keyCode: 40) == nil)
        #expect(parse(.command, "k") == nil, "the jump panel was deleted, ⌘K is not claimed")
    }

    /// This is not defensive redundancy; it blocks a real defect that **would make the feature not work at all**:
    /// `.deviceIndependentFlagsMask` wraps `.capsLock` / `.numericPad` /
    /// `.function`, and macOS arrow keys **always carry** the latter two. Written with that mask,
    /// Cmd+Opt+arrow keys would never fire on a real machine while the unit test (constructing its own flags)
    /// is green — exactly "the test passes for a reason other than the one you think".
    @Test("irrelevant modifier bits do not affect the decision")
    func irrelevantModifierBitsAreIgnored() {
        #expect(parse([.command, .capsLock], "d") == .split(.right),
                "with caps lock on Cmd+D stops working")
        #expect(parse([.command, .option, .numericPad, .function], keyCode: 124)
                == .moveFocus(.right),
                "real arrow key events always carry numericPad + function, which is what production looks like")
    }

    /// Moved over from PortFlowTests.swift (M3): it has zero dependency on the port forensics machinery and only calls
    /// `PaneShortcut.parse`, the same concern as "irrelevant modifier bits do not affect the decision" above
    /// (the manual entry must fire with caps lock on too).
    @Test("Cmd+Shift+P parses into the manual entry")
    func parsesManualShortcut() {
        #expect(parse([.command, .shift, .capsLock], "P", keyCode: 35) == .inspectPort)
    }

    @Test("⇧⌘R toggles the runbook, caps lock does not matter; ⌘R is not claimed")
    func shiftCommandRTogglesRunbook() {
        #expect(parse([.command, .shift], "R") == .toggleRunbook)
        #expect(parse([.command, .shift, .capsLock], "R") == .toggleRunbook)
        #expect(parse(.command, "r") == nil)
    }

    @Test("⇧⌘K opens Quick Launch")
    func shiftCommandKOpensQuickLaunch() {
        #expect(parse([.command, .shift], "K") == .quickLaunch)
        #expect(parse([.command, .shift], "k") == .quickLaunch)
    }

    /// ⌃K is "delete to end of line" for the shell (readline/zle) and Claude Code, and must be sent into the terminal unchanged.
    /// It used to be recognized as the jump panel too, and the terminal never received it.
    @Test("⌃K is not intercepted, left to the terminal")
    func controlKPassesThroughToTerminal() {
        #expect(parse(.control, "k") == nil)
    }

    @Test("⇧⌘↩ zoom / restore; both the main keyboard and keypad Return are recognized, ⌘↩ is not")
    func shiftCommandReturnTogglesZoom() {
        #expect(parse([.command, .shift], "\r", keyCode: 36) == .toggleZoom)
        #expect(parse([.command, .shift], "\u{3}", keyCode: 76) == .toggleZoom)
        #expect(parse(.command, "\r", keyCode: 36) == nil)
    }
}
