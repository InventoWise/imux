import AppKit
import SwiftUI

/// The thin scroller for the sidebar (owner request, 2026-10-28: "make the scrollbar thinner"): draws only a 5pt rounded knob and no track.
/// Dragging the knob and clicking blank space to page remain `NSScroller`'s own.
///
/// **Only the knob gets thinner; the scroller strip itself is still 17pt wide.** When System Settings "Show scroll bars: Always" is set, SwiftUI's
/// `ScrollView` lays out content at the system legacy scroller's width (`NSScroller.scrollerWidth`, measured 17pt on macOS 26):
/// even with a 10pt subclass that overrides `scrollerWidth` plus `.controlSize(.small)`, the content width is still
/// the sidebar width minus 17 (253 measured for a 270-wide sidebar), while on the AppKit side the visible area gives up 10pt, leaving a 7pt empty strip.
/// So the width is not overridden, staying consistent with the room SwiftUI reserves, and the knob is drawn in the middle of the strip.
final class ThinScroller: NSScroller {
    /// The knob width.
    static let knobWidth: CGFloat = 5

    /// Normally the gray of the fg3 level, one level darker (fg2) while dragging.
    private static let knobColor = IMuxColor.nsDyn(dark: NSColor(white: 1, alpha: 0.36), light: NSColor(white: 0, alpha: 0.36))
    private static let knobActiveColor = IMuxColor.nsDyn(dark: NSColor(white: 1, alpha: 0.56), light: NSColor(white: 0, alpha: 0.55))

    private var dragging = false

    /// Callback when "whether it takes width" changes: it takes width only when the style is legacy and it is shown (the list exceeds one screen); the overlay style floats over the content and takes none.
    var onTakesWidthChange: ((Bool) -> Void)?
    var takesWidth: Bool { scrollerStyle == .legacy && !isHidden }

    /// `NSScrollView` auto-hides the scroller via `isHidden`; a change of the system scroller setting goes via `scrollerStyle`.
    override var isHidden: Bool { didSet { if isHidden != oldValue { onTakesWidthChange?(takesWidth) } } }
    override var scrollerStyle: NSScroller.Style {
        didSet { if scrollerStyle != oldValue { onTakesWidthChange?(takesWidth) } }
    }

    /// When the system uses auto-hiding overlay scrollers it fades in and out as usual, and is not forced back to an always-visible legacy one by this subclass.
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

    override func drawKnob() {
        // Horizontally center by its own bounds: the x of `rect(for: .knob)` is unreliable (measured x = -4, width 11 after swapping in the subclass);
        // vertically (position and length) it is used as is.
        let slot = rect(for: .knob)
        guard slot.height > 0 else { return }
        let knob = NSRect(x: bounds.midX - Self.knobWidth / 2, y: slot.minY + 2,
                          width: Self.knobWidth, height: max(slot.height - 4, Self.knobWidth))
        (dragging ? Self.knobActiveColor : Self.knobColor).setFill()
        NSBezierPath(roundedRect: knob, xRadius: Self.knobWidth / 2, yRadius: Self.knobWidth / 2).fill()
    }

    override func trackKnob(with event: NSEvent) {
        dragging = true
        needsDisplay = true
        super.trackKnob(with: event)  // loops here during the drag, returns only on release
        dragging = false
        needsDisplay = true
    }
}

/// Replaces the vertical scroller of the enclosing SwiftUI `ScrollView` with `ThinScroller` and writes whether it takes width into `takesWidth`
/// (the sidebar uses it to tighten the right margin). Put it in the `ScrollView`'s **content** (`.background(ThinScrollerInstaller(...))`):
/// on entering the window it follows `enclosingScrollView` to find the `NSScrollView` hosting it.
struct ThinScrollerInstaller: NSViewRepresentable {
    @Binding var takesWidth: Bool

    func makeNSView(context: Context) -> NSView {
        let probe = Probe()
        probe.report = report
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? Probe)?.report = report
    }

    /// The report is deferred to the next turn: `isHidden` is changed during `NSScrollView` layout (`tile`), and changing SwiftUI state right then
    /// would land in the middle of a view update. No write when the value is unchanged, to avoid recomputing the sidebar for nothing.
    private func report(_ value: Bool) {
        let binding = $takesWidth
        DispatchQueue.main.async { if binding.wrappedValue != value { binding.wrappedValue = value } }
    }

    private final class Probe: NSView {
        var report: ((Bool) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, let scrollView = enclosingScrollView else { return }
            let scroller = scrollView.verticalScroller as? ThinScroller ?? {
                let thin = ThinScroller()
                scrollView.verticalScroller = thin
                return thin
            }()
            scroller.onTakesWidthChange = { [weak self] in self?.report?($0) }
            report?(scroller.takesWidth)
        }
    }
}
