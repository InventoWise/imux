import AppKit
import Testing
@testable import IMuxUI

@Suite("Special-key interception")
@MainActor
struct SpecialKeyTests {
    private func keyEvent(keyCode: UInt16, shift: Bool) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero,
            modifierFlags: shift ? [.shift] : [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: keyCode)!
    }

    @Test("Shift+Enter is recognized as a special key")
    func shiftEnterIsRecognised() {
        #expect(SpecialKeyInterceptor.specialKey(for: keyEvent(keyCode: 36, shift: true)) == .shiftEnter)
    }

    @Test("Intercept only Shift+Enter, nothing else", arguments: [
        // A plain Enter must **not** be intercepted: it takes the byte-by-byte path and is encoded by the terminal according to the pane's current mode.
        (UInt16(36), false),
        // Other keys (Shift+A) are not intercepted
        (UInt16(0), true),
    ])
    func otherKeysAreNotIntercepted(keyCode: UInt16, shift: Bool) {
        #expect(SpecialKeyInterceptor.specialKey(for: keyEvent(keyCode: keyCode, shift: shift)) == nil)
    }
}
