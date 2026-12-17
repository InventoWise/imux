import AppKit
import SwiftTerm
import Testing
@testable import IMuxUI

@Suite("caret blink: hard on/off, no fading")
@MainActor
struct CaretBlinkTests {
    @Test("criteria: it must blink, have focus, and be long enough since the last output to follow the phase off; otherwise always on")
    func visibility() {
        let idle = CaretBlink.holdAfterActivity + 1
        #expect(!CaretBlink.visible(blinks: true, focused: true, phaseOn: false, sinceActivity: idle))
        #expect(CaretBlink.visible(blinks: true, focused: true, phaseOn: true, sinceActivity: idle))
        #expect(CaretBlink.visible(blinks: false, focused: true, phaseOn: false, sinceActivity: idle))
        #expect(CaretBlink.visible(blinks: true, focused: false, phaseOn: false, sinceActivity: idle))
        #expect(CaretBlink.visible(blinks: true, focused: true, phaseOn: false, sinceActivity: 0.1))
    }

    @Test("what is handed to SwiftTerm is a non-blinking style (the cursor layer has no fade animation), the style the program asked for stays in options")
    func swiftTermGetsSteadyStyle() throws {
        let view = FocusClaimingTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let terminal = view.getTerminal()
        view.cursorStyleChanged(source: terminal, newStyle: terminal.options.cursorStyle)
        // DECSCUSR 1: blinking block.
        view.feed(byteArray: Array("\u{1B}[1 q".utf8)[...])
        #expect(terminal.options.cursorStyle == .blinkBlock)
        // On gaining focus SwiftTerm rebuilds the animation from the style (`becomeFirstResponder` → `updateCursorStyle`).
        _ = view.becomeFirstResponder()
        let caret = try #require(view.caretSubview?.layer)
        #expect(caret.animationKeys() == nil)
        #expect(CursorStyle.blinkBar.steady == .steadyBar && !CursorStyle.steadyBar.blinks)
    }
}
