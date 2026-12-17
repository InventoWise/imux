import AppKit
import Foundation
import SwiftTerm

/// Translates the callbacks of `TerminalViewDelegate` into closures, so PaneController need not inherit NSObject,
/// and the Coordinator itself can be tested apart from tmux.
///
/// `@preconcurrency` is required: `TerminalViewDelegate` predates Swift concurrency and has no
/// `@MainActor` annotation, so a `@MainActor` class conforming to it directly is judged a cross-isolation conformance. AppKit in fact
/// calls these methods only on the main thread, so this takes on that judgment rather than downgrading the whole class to nonisolated.
@MainActor
public final class TerminalViewCoordinator: NSObject, @preconcurrency TerminalViewDelegate {
    /// Input bytes encoded by the terminal. Text committed by an IME also comes out here.
    public var onInput: (([UInt8]) -> Void)?
    /// Besides cols/rows it carries **the pixels the grid itself occupies** (`getOptimalFrameSize`) -- letterbox
    /// and the pane layout need the cell metrics, while SwiftTerm's `cellDimension` is internal and can only be derived back.
    /// `bounds` is not used: bounds contains a remainder too small to fit a cell (and once also contained a 17pt scroller reservation),
    /// the cell derived by division comes out too large and drifts with the window size (measured 8.13-8.33, true value 8), and the number of columns reported to tmux by the group using it
    /// does not match the number of columns SwiftTerm lays out by frame.
    public var onResize: ((Int, Int, CGSize) -> Void)?
    public var onTitle: ((String) -> Void)?
    public var onBell: (() -> Void)?

    public override init() { super.init() }

    public func send(source: TerminalView, data: ArraySlice<UInt8>) {
        onInput?(Array(data))
    }

    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        onResize?(newCols, newRows, source.getOptimalFrameSize().size)
    }

    public func setTerminalTitle(source: TerminalView, title: String) {
        onTitle?(title)
    }

    public func bell(source: TerminalView) {
        onBell?()
    }

    // --- The following are not consumed in Phase 1, but the protocol has no default implementation, so they must be provided.
    //     Each says why it is not done now, so the next person reading the code does not take it for an omission.

    /// The pane's cwd. Phase 4's Workspace will use it for project attribution inference.
    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    /// Scroll position. Phase 1 has only one pane; history paging (§19) is left for later.
    /// Scrollback scroll. The command status bar (`CommandMarks`) recomputes mark positions by the visible area.
    public var onScrolled: (() -> Void)?

    public func scrolled(source: TerminalView, position: Double) { onScrolled?() }

    /// ⌘-click on a URL (an OSC 8 hyperlink, or one SwiftTerm recognized from text): open with the default browser (owner decision, 2026-10-26).
    /// Only http / https: `file:` and custom schemes can launch local programs directly, and a ⌘-click should not have such a consequence.
    /// To open with another browser, right-click the URL (the link group of `TerminalMenu`).
    public func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = Browsers.webURL(link) else { return }
        NSWorkspace.shared.open(url)
    }

    /// OSC 52. §61 lists it as the lifeline of the remote scenario, but Phase 1 is local,
    /// and client-side selection copy is handled by TerminalView itself. Left for the SSH phase.
    public func clipboardCopy(source: TerminalView, content: Data) {}
    public func clipboardRead(source: TerminalView) -> Data? { nil }

    /// iTerm2 private protocol (images etc.). §61 lists it as experimental, no promise.
    public func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

    /// Dirty row range. SwiftTerm redraws by itself, and we need no extra action.
    public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
