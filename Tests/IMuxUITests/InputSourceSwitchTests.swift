import AppKit
import Carbon
import SwiftTerm
import Testing
@testable import IMuxUI

/// Switch to the English input source when entering the terminal (owner decision, 2026-10-28). The real switch (`TISSelectInputSource`) is not run in tests —
/// it would change the developer machine's input method; here two rules are pinned: which input sources need switching, and when counts as "entering the terminal".
@Suite("entering the terminal switches to the English input source", .serialized)
@MainActor
struct InputSourceSwitchTests {

    @Test("only input methods need switching; a keyboard layout already (ABC, US, German...) is left alone")
    func onlyInputMethodsSwitch() {
        #expect(KeyboardInputSource.needsSwitch(currentType: kTISTypeKeyboardInputMode as String))
        #expect(KeyboardInputSource.needsSwitch(currentType: kTISTypeKeyboardInputMethodWithoutModes as String))
        #expect(KeyboardInputSource.needsSwitch(currentType: nil), "treated as an input method when the type cannot be read")
        #expect(!KeyboardInputSource.needsSwitch(currentType: kTISTypeKeyboardLayout as String))
    }

    private func makeTerminal(_ paneID: String) -> FocusClaimingTerminalView {
        let view = FocusClaimingTerminalView(frame: CGRect(x: 0, y: 0, width: 300, height: 300),
                                             font: nil, options: .default)
        view.paneID = paneID
        return view
    }

    /// Entering the terminal from the input box counts as "entering", switching between two panes does not: the user has just switched to Chinese in one pane,
    /// and clicking another pane must not switch it back to English. Claiming again when it is already that one does not count either.
    @Test("called once when entering the terminal from elsewhere; not called when focus moves between panes")
    func firesOnlyWhenEnteringFromOutside() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let left = makeTerminal("%1")
        let right = makeTerminal("%2")
        right.frame.origin.x = 400
        let field = NSTextField(frame: NSRect(x: 0, y: 350, width: 200, height: 22))
        window.contentView?.addSubview(left)
        window.contentView?.addSubview(right)
        window.contentView?.addSubview(field)

        // The hook is global and tests run in parallel: only count these two views of our own.
        var entered: [String] = []
        let previous = TerminalFocus.onEnterTerminal
        TerminalFocus.onEnterTerminal = { view in
            if let terminal = view as? FocusClaimingTerminalView, terminal === left || terminal === right {
                entered.append(terminal.paneID ?? "?")
            }
        }
        defer { TerminalFocus.onEnterTerminal = previous; window.close() }

        window.makeFirstResponder(field)
        #expect(TerminalFocus.claim(left))
        #expect(entered == ["%1"], "entering the terminal from the input box: switch once")

        #expect(TerminalFocus.claim(right))
        #expect(entered == ["%1"], "switching between panes: no switch")

        #expect(TerminalFocus.claim(right))
        #expect(entered == ["%1"], "already it: no switch")

        window.makeFirstResponder(field)
        #expect(TerminalFocus.claim(right))
        #expect(entered == ["%1", "%2"], "back to the input box and re-entering: switch once more")
    }
}
