import AppKit
import Foundation
import Testing
@testable import IMuxUI

/// The title-bar row (`TitleBarView`: the collapse / expand sidebar and search buttons) is **aligned on one line** with the system traffic lights.
///
/// In the design mockup both sit on one line in the 40pt title bar, because the HTML prototype's traffic lights are self-drawn dots
/// that can be placed anywhere. The real app uses the system's genuine controls (for the reason see `TitleBarView`), whose vertical position is decided by
/// macOS and which **we cannot and should not move**, so the only way is the reverse: move this row onto their line.
///
/// What is pinned here is the arithmetic of that move; where the traffic lights really are is up to AppKit, to be read and never guessed.
@MainActor
struct TitleBarAlignmentTests {
    /// A 40pt strip centers the row at 20pt by default. If the traffic-light center is at 14pt, the row must move up 6pt.
    @Test("Move the row up by the traffic-light center")
    func offsetsRowToTrafficLightCenter() {
        #expect(TitleBarView.rowOffset(trafficLightCenterY: 14, barHeight: 40) == -6)
        #expect(TitleBarView.rowOffset(trafficLightCenterY: 20, barHeight: 40) == 0)
        #expect(TitleBarView.rowOffset(trafficLightCenterY: 26, barHeight: 40) == 6)
    }

    @Test("Cannot measure or measures an absurd value: do not move", arguments: [
        // If it cannot be measured, **do not move**: fall back to the original centering. Better to be off by 6pt than to move by
        // a guessed constant: the position of the system buttons changes across macOS versions, and on the versions where the guess is wrong the move would be farther off.
        nil,
        // An absurd value is treated as not measured: 0 or a negative number means the measurement went wrong (button not laid out yet, coordinate conversion went astray),
        // and likewise one outside the 40pt strip: moving by it would throw the whole row out of the title bar.
        CGFloat(0), -5, 41, 200,
    ] as [CGFloat?])
    func keepsCenteredWhenUnmeasuredOrAbsurd(value: CGFloat?) {
        #expect(TitleBarView.rowOffset(trafficLightCenterY: value, barHeight: 40) == 0)
    }

    /// Measure once on a real window: `fullSizeContentView` + transparent title bar (the same as `runIMuxApp`).
    /// Assert only "lands inside the title bar and is higher than centered": how many pt exactly is for AppKit to decide.
    @Test("The traffic-light center can be measured on a real window")
    func measuresRealWindow() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))

        let center = try #require(TitleBarView.trafficLightCenterY(in: window))
        #expect(center > 0 && center < IMuxMetric.titleBarHeight,
                "the traffic-light center should fall within the title bar height, got \(center)")
        #expect(center < IMuxMetric.titleBarHeight / 2,
                "the system places the traffic lights at the standard title-bar position, necessarily above the midline of the 40pt strip")
    }

    /// **The flipped coordinate system must be recognized.** `NSHostingView` is flipped (SwiftUI uses a top-left origin),
    /// while an ordinary `NSView` is not. Computing as if unflipped would give `700 - 16 = 684` in the real app,
    /// a number that the absurd-value guard blocks outright, with the symptom "changed but as good as unchanged" (measured exactly so:
    /// the divider was already back at y=39, yet the pill center still sat at 19.5).
    @Test("A flipped contentView: use midY directly, do not subtract the height again")
    func handlesFlippedContentView() throws {
        final class FlippedView: NSView {
            override var isFlipped: Bool { true }
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.contentView = FlippedView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))

        let center = try #require(TitleBarView.trafficLightCenterY(in: window))
        #expect(center > 0 && center < IMuxMetric.titleBarHeight,
                "under a flipped coordinate system a value inside the title bar should also be measured, got \(center)")
    }

    @Test("No window: cannot be measured")
    func returnsNilWithoutWindow() {
        #expect(TitleBarView.trafficLightCenterY(in: nil) == nil)
    }

    /// After the port list and the runbook moved into the title bar there are three buttons in the row (2026-10-28). They must fit even with the sidebar dragged to its narrowest,
    /// otherwise the buttons would press against the traffic lights or widen the sidebar column.
    @Test("The three buttons fit when the sidebar is at its narrowest")
    func buttonsFitNarrowestSidebar() {
        let needed = TitleBarView.minimumWidth(buttons: 3)
        #expect(needed <= IMuxMetric.sidebarWidthRange.lowerBound,
                "the three buttons need \(needed)pt, the narrowest sidebar is \(IMuxMetric.sidebarWidthRange.lowerBound)pt")
        // Prevent the formula itself from degrading into a constant: one more button means one more share of width.
        #expect(TitleBarView.minimumWidth(buttons: 4) - needed == TitleBarView.buttonWidth + TitleBarView.buttonSpacing)
    }
}
