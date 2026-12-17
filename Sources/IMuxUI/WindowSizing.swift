import CoreGraphics
import Foundation

/// How large the window should be at launch.
///
/// Two priority levels, neither can be missing:
/// 1. **The size at the last close** -- handled by AppKit's `setFrameUsingName`, not here.
///    Its failure to restore (first launch) is exactly the signal that "level 2 should apply".
/// 2. **Grow by the number of blocks** -- let each block get the size it would have alone in the baseline window. This is the whole content of this type.
///
/// The product stance of level 2 is: **if the screen can hold it, grow the window first, and compress the blocks only when it cannot**.
/// The principle is "better to move the window than to sacrifice terminal readable width by default" (widening when the ports right sidebar opened also followed this rule,
/// and that was removed after the ports view was changed to replace the terminal area, spec 2026-10-16-imux-port-view-design §3.2).
///
/// `chrome` is always passed in **measured** by the caller (window content size - the size the main-area block actually got),
/// not hard-computed here as `sidebarWidth + padding`. Once the layout changes, the hard-computed one silently goes inaccurate
/// with no test turning red; the measured one follows automatically. An open file bar / ports bar is naturally counted in too.
public enum WindowSizing {
    /// The baseline window content size of the design draft: this is how big one block is when it has the window alone.
    public static let baseContentSize = CGSize(width: 1112, height: 700)

    /// The default size of one block = baseline window minus chrome.
    public static func defaultBlockSize(chrome: CGSize) -> CGSize {
        CGSize(width: max(0, baseContentSize.width - chrome.width),
               height: max(0, baseContentSize.height - chrome.height))
    }

    /// Spacing between blocks (design draft).
    public static let defaultGap: CGFloat = 8

    /// How large the window content must be for every block in a `columns × rows` arrangement to get the default size.
    /// The main area is now always 1×1 (spec 2026-10-15), and the spacing term is 0.
    public static func desiredContentSize(columns: Int, rows: Int, chrome: CGSize) -> CGSize {
        let block = defaultBlockSize(chrome: chrome)
        let n = CGFloat(max(columns, 1)), m = CGFloat(max(rows, 1))
        let gap = defaultGap
        return CGSize(width: chrome.width + block.width * n + gap * (n - 1),
                      height: chrome.height + block.height * m + gap * (m - 1))
    }

    /// Place the desired size onto the screen: **pin the top-left corner and grow to the lower right**; if it pushes past the boundary, move the whole thing back,
    /// and only if it still does not fit against the edge, clamp to the screen size.
    ///
    /// Clamping is the last step and not the first -- which is exactly the whole geometric meaning of "expand at the default size
    /// under the screen size, rather than compress by default".
    public static func place(frameSize: CGSize, anchoredAt current: CGRect,
                             in visible: CGRect) -> CGRect {
        let w = min(frameSize.width, visible.width)
        let h = min(frameSize.height, visible.height)

        var x = current.origin.x
        if x + w > visible.maxX { x = visible.maxX - w }
        x = max(x, visible.minX)

        // AppKit's y axis points up, so "top edge stays" = maxY unchanged.
        var y = current.maxY - h
        if y < visible.minY { y = visible.minY }
        if y + h > visible.maxY { y = visible.maxY - h }

        return CGRect(x: x, y: y, width: w, height: h)
    }
}
