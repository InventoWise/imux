import AppKit
import Foundation

/// At launch, size the window by the number of blocks -- **done only once, and only when there is no saved size**.
///
/// Why it must wait until the view layer: at the moment the window is created tmux is not connected yet, and whether there is a session,
/// and which one is selected, are all unknown. Blocks exist only after the first snapshot arrives.
///
/// Why only once: stretching the window gives the main-area block a new size, and the new size calls back here. Without `pending`
/// to cut it off, that is a self-excited loop. After it has run once, however the user drags, we never interfere again -- that is their size,
/// and `setFrameAutosaveName` records it, and the next launch goes through priority level 1.
///
/// The shape is copied from `PortPanelPresence`: held by `@State` in the view layer, with `HostWindowReader` feeding the window.
@MainActor
public final class WindowAutosizer {
    /// The key name AppKit uses to save the window frame.
    public static let autosaveName = "IMuxMainWindow"

    /// Written by `runIMuxApp` at launch: whether `setFrameUsingName` restored a saved size.
    ///
    /// Static rather than passed through parameters, because the root view is constructed by the caller and this information has no ready channel;
    /// and the process has only one main window, and the AppKit lifecycle has singleton semantics anyway
    /// (`IMuxAppDelegate.retained` already does the same). Read away at construction, and no longer depended on afterward.
    public static var needsInitialSizing = true

    private weak var host: NSWindow?
    private var pending: Bool

    public init(pending: Bool = WindowAutosizer.needsInitialSizing) {
        self.pending = pending
    }

    public func attach(to window: NSWindow?) { host = window }

    /// Called once each time the view layer measures the main-area block size. Only the first call does real work.
    ///
    /// - Parameters:
    ///   - columns: how many columns (always 1 in the main area).
    ///   - rows: how many blocks in the tallest column (always 1 in the main area).
    ///   - blockArea: the size the main-area block **actually got**. The chrome is derived backward from it, not computed by hand.
    public func consider(columns: Int, rows: Int, blockArea: CGSize) {
        guard pending, columns > 0, blockArea.width > 0, blockArea.height > 0,
              let host, let screen = host.screen ?? NSScreen.main else { return }
        pending = false

        let content = host.contentRect(forFrameRect: host.frame).size
        let chrome = CGSize(width: content.width - blockArea.width,
                            height: content.height - blockArea.height)
        let desired = WindowSizing.desiredContentSize(columns: columns, rows: rows, chrome: chrome)

        // Grow only, never shrink: the user's window is already larger than needed, and there is no reason to narrow it for them.
        guard desired.width > content.width + 0.5 || desired.height > content.height + 0.5 else {
            return
        }
        let frameSize = host.frameRect(forContentRect: CGRect(origin: .zero, size: desired)).size
        host.setFrame(WindowSizing.place(frameSize: frameSize, anchoredAt: host.frame,
                                         in: screen.visibleFrame),
                      display: true, animate: false)
    }
}
