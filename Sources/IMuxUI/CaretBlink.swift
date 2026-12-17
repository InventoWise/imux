import AppKit
import QuartzCore
import SwiftTerm

// Caret blink: show / hide directly, no fade.
//
// SwiftTerm's blink adds a 0.7-second, easeIn, back-and-forth opacity animation to the caret layer (`CaretView.updateAnimation`),
// which looks like a breathing fade (owner feedback, 2026-10-16: wants a hard on/off). That animation and the caret view are both internal,
// so their parameters cannot be changed. Approach: any style handed to SwiftTerm is swapped for a non-blinking one (so it adds no animation), while the style the program wants is still recorded in
// `terminal.options.cursorStyle` (`setCursorStyle` writes it first, then notifies the view), and the timer here cuts hard on and off according to it.

extension CursorStyle {
    var blinks: Bool {
        switch self {
        case .blinkBlock, .blinkUnderline, .blinkBar: true
        case .steadyBlock, .steadyUnderline, .steadyBar: false
        }
    }

    var steady: CursorStyle {
        switch self {
        case .blinkBlock: .steadyBlock
        case .blinkUnderline: .steadyUnderline
        case .blinkBar: .steadyBar
        case .steadyBlock, .steadyUnderline, .steadyBar: self
        }
    }
}

/// The on/off beat. The same order of magnitude as the insertion point of a macOS text field (about one change per 0.5 seconds).
enum CaretBlink {
    static let interval: TimeInterval = 0.5
    /// Stay lit for this long after output (typing echo, shell redraw), so the caret does not blink while typing.
    static let holdAfterActivity: TimeInterval = 0.5

    /// Whether the caret should be lit on this beat. A pure function.
    static func visible(blinks: Bool, focused: Bool, phaseOn: Bool, sinceActivity: TimeInterval) -> Bool {
        guard blinks, focused, sinceActivity >= holdAfterActivity else { return true }
        return phaseOn
    }
}

extension FocusClaimingTerminalView {
    /// SwiftTerm's caret view (the internal type `CaretView`), found by type name. If it is not found, do nothing.
    var caretSubview: NSView? {
        subviews.first { String(describing: type(of: $0)) == "CaretView" }
    }

    /// One timer tick: flip the phase and set the caret layer's opacity by the criterion (implicit animation off, hard cut).
    func blinkTick(now: Date = Date()) {
        blinkPhaseOn.toggle()
        applyCaretVisibility(now: now)
    }

    func applyCaretVisibility(now: Date = Date()) {
        guard let layer = caretSubview?.layer else { return }
        let visible = CaretBlink.visible(blinks: getTerminal().options.cursorStyle.blinks,
                                         focused: hasFocus && window?.isMainWindow == true,
                                         phaseOn: blinkPhaseOn,
                                         sinceActivity: now.timeIntervalSince(lastCaretActivity))
        let opacity: Float = visible ? 1 : 0
        guard layer.opacity != opacity else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = opacity
        CATransaction.commit()
    }

    /// Output arrived: the caret lights up immediately and the timing restarts.
    func noteCaretActivity(now: Date = Date()) {
        lastCaretActivity = now
        blinkPhaseOn = true
        applyCaretVisibility(now: now)
    }

    func startCaretBlink() {
        caretBlinkTimer?.invalidate()
        let timer = Timer(timeInterval: CaretBlink.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.blinkTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        caretBlinkTimer = timer
    }

    func stopCaretBlink() {
        caretBlinkTimer?.invalidate()
        caretBlinkTimer = nil
    }
}
