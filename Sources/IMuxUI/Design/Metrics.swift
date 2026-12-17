import SwiftUI

/// The design spec's size tokens (font size / line height / corner radius / spacing / column width).
///
/// The design spec is a macOS-style desktop window, and the handoff notes say "treat all px values below as pt",
/// so the numbers here are **verbatim identical** to the numbers on the spec, with no conversion.
public enum IMuxMetric {

    // MARK: - Column widths and fixed heights

    /// Design invariant: the terminal area is **constantly 860pt**; the right-hand columns (file browser, port panel) are paid for by widening the window,
    /// not by squeezing the terminal. Window width = the sum of the columns.
    public static let terminalWidth: CGFloat = 860
    /// The default sidebar width. Draggable, within `sidebarWidthRange`.
    public static let sidebarWidth: CGFloat = 300
    public static let sidebarWidthRange: ClosedRange<CGFloat> = 200...400
    public static func clampSidebarWidth(_ width: CGFloat) -> CGFloat {
        min(max(width, sidebarWidthRange.lowerBound), sidebarWidthRange.upperBound).rounded()
    }
    /// The minimum size the terminal area (the right-hand column, including the block title bar, path bar and tmux status bar) can shrink to.
    /// Without it the window could be dragged until only a few columns of terminal remain, tmux would squeeze the pane to a single-digit column width, and even the shell prompt would wrap.
    /// With the default font (cell 8×16pt) about 60 columns × 15 rows. The window's minimum size is pushed to `NSHostingView` by SwiftUI as the sum of the columns,
    /// with the sidebar width and the port-column toggle automatically counted, so no second copy is kept on the AppKit side.
    public static let terminalMinWidth: CGFloat = 480
    public static let terminalMinHeight: CGFloat = 360

    public static let titleBarHeight: CGFloat = 40
    public static let blockHeaderHeight: CGFloat = 26
    public static let blockCwdHeight: CGFloat = 28
    public static let panelHeaderHeight: CGFloat = 30
    public static let hairline: CGFloat = 1

    // MARK: - Corner radius

    public static let radiusWindow: CGFloat = 10
    public static let radiusBlock: CGFloat = 8
    public static let radiusCard: CGFloat = 9
    /// tabs, menu overlays
    public static let radiusTab: CGFloat = 7
    /// sidebar rows, menu items, small buttons, file rows
    public static let radiusRow: CGFloat = 5
    public static let radiusMenuItem: CGFloat = 4
    /// the ⇧⌘K quick launch panel and the kill sheet
    public static let radiusOverlay: CGFloat = 12
    public static let radiusChip: CGFloat = 4

    // MARK: - Icons

    public static let iconSize: CGFloat = 13
    /// The icon click hit area (a square). The design spec says 18pt — far smaller than Apple HIG's 44pt touch standard,
    /// but that standard is for fingers; this is a mouse-driven desktop app, and the spec's 18pt is the same order of magnitude as macOS's own
    /// window buttons (12pt dots). Keyboard accessibility is guaranteed separately, not by enlarging the hit area.
    public static let iconHit: CGFloat = 18
    public static let iconGap: CGFloat = 4

    // MARK: - Font sizes

    public static let fontMicro: CGFloat = 10
    public static let fontMeta: CGFloat = 10.5
    public static let fontSmall: CGFloat = 11
    public static let fontTerm: CGFloat = 11.5
    public static let fontBody: CGFloat = 12
    public static let fontEntry: CGFloat = 12.5
    public static let fontRow: CGFloat = 13
    public static let fontSearch: CGFloat = 18

    // MARK: - Fonts

    public static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    /// Monospaced. The design spec's rule: **paths, commands, PIDs, port numbers, session names and timestamps are always monospaced**.
    ///
    /// **A companion discipline that is more prone to cause trouble than the font itself**: whenever a number is stuffed into a `Text("…\(n)…")`
    /// style **string literal interpolation**, SwiftUI goes through `LocalizedStringKey` and adds a locale thousands separator
    /// to the integer — off-screen rendering measured `Port 13,000` and `PID 13,000` caught in the act. Port numbers and pids
    /// get copied into `kill` / `lsof` commands, and one extra comma makes them wrong. In such places always use
    /// `Text(verbatim:)`, or first assemble a `String` and pass it (the `StringProtocol` path of `Text(_:)`
    /// does not localize).
    public static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    // MARK: - Motion

    /// Apart from the spinner the design spec has **no transition animations at all**, and says "if the target environment has a unified transition duration,
    /// 100–150ms ease-out may be added, but not over 200ms". Take the lower bound 120ms: the hover state is a high-frequency event on
    /// the desktop, and the longer it is, the stickier it feels.
    public static let hover: Animation = .easeOut(duration: 0.12)
    /// The re-check delay after SIGTERM.
    public static let recheckDelay: Duration = .milliseconds(1200)
    /// How long the copy-success checkmark + accent highlight lasts.
    public static let copiedHold: Duration = .seconds(5)
    /// How long the sidebar "enabled" hint bar lasts.
    public static let hintDoneHold: Duration = .milliseconds(1600)
}

extension View {
    /// Fix a single line of text's height per the design spec's line-height.
    ///
    /// SwiftUI has no direct line-height; for **single-line** text, a fixed line height is the exact
    /// translation of the value in the spec (`lineSpacing` changes the **inter**-line spacing, which is always 0 for a single line, so it cannot translate).
    func imuxLine(_ height: CGFloat) -> some View {
        frame(height: height)
    }

    /// A 1pt divider. Uses `overlay` rather than `Divider()`: `Divider`'s thickness and color follow the system,
    /// whereas the design spec wants the one definite value `--sep`.
    func imuxBorder(_ color: Color, width: CGFloat = 1, radius: CGFloat = 0) -> some View {
        overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(color, lineWidth: width))
    }
}

/// A 1pt `--sep` divider (horizontal or vertical).
public struct IMuxSeparator: View {
    public enum Axis { case horizontal, vertical }
    let axis: Axis
    var length: CGFloat?
    var color: Color = IMuxColor.sep

    public init(_ axis: Axis, length: CGFloat? = nil, color: Color = IMuxColor.sep) {
        self.axis = axis
        self.length = length
        self.color = color
    }

    public var body: some View {
        Rectangle()
            .fill(color)
            // `length == nil` = **fill the other axis** (`Rectangle` itself is flexible,
            // pinning only the 1pt dimension is enough). This used to read `length ?? 11` — so
            // the sidebar's "right-hand divider running to the bottom" drew only a short 11pt stub, which a measured screenshot finally revealed.
            .frame(width: axis == .vertical ? 1 : length,
                   height: axis == .horizontal ? 1 : length)
    }
}
