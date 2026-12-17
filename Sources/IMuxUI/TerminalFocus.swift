import AppKit

/// Who owns keyboard focus.
///
/// Why this is needed: under the per-episode architecture of §13, every time a "pane becomes visible"
/// **the old TerminalView is destroyed and a brand-new one built** (`ContentView.terminal` uses
/// `.id(ObjectIdentifier(controller))` to force a new instance). AppKit does not move the first
/// responder over -- as soon as the old view leaves the window, focus is taken back by the window itself, and the user's
/// further typing does nothing until they click the terminal with the mouse. Phase 1 never swapped views, and AppKit's
/// default first responder stayed valid, so this never surfaced; after Phase 2
/// **no code makes the new view the first responder**. The three symptoms found in manual acceptance
/// (focus goes to the sidebar after a rename commit, a new tab cannot be typed into directly, switching tabs cannot be typed into directly)
/// share the same root cause.
///
/// Deliberately touch focus at only **two moments**, not grab unconditionally on every view update:
/// 1. The new episode's terminal view enters the window -> `claim` (see `FocusClaimingTerminalView`)
/// 2. A rename ends -> the owner of the rename input gives focus back to `terminal(in:)` (the current caller is
///    the in-row rename of the sidebar session title; the double-click rename on the tab bar was removed with spec 2026-10-15)
///
/// Grabbing focus too eagerly is a defect of its own: after the user clicks the sidebar or any input field, focus must stay
/// where they handed it, until the next real episode change.
@MainActor
enum TerminalFocus {
    /// The windows that are being renamed -- **stored per window**, not a process-wide `Bool`.
    ///
    /// It used to be `private(set) static var isRenaming = false`: one per process,
    /// and whenever any window was renaming, the `claim` below would refuse new episodes of **all** windows
    /// grabbing focus. Design doc §24 (V1.1) wants multiple native windows, and then this would become
    /// "renaming one window freezes the newly opened tabs of every other window"; even now a problem of the same kind
    /// can be blown up in tests -- `InterceptorDispatchTests` and this file's tests are two different
    /// suites, Swift Testing runs them concurrently by default, and if one is renaming while the other happens to create a terminal
    /// view, it hits a focus-claim failure that has nothing to do with itself.
    ///
    /// `NSHashTable.weakObjects()` is used instead of a `Set` keyed by `ObjectIdentifier`:
    /// after a window closes and is released the entry disappears from the table by itself, with no need for "every begin strictly
    /// paired with an end" to prevent leaks; more importantly it avoids the `ObjectIdentifier` reuse pitfall --
    /// a mismatched begin/end would let an old address reused after release mark a completely unrelated new
    /// window as "renaming", and it would never get focus again. Associated objects are not used either
    /// (`objc_setAssociatedObject`): that needs a separate stable key address outside `NSWindow`, and under Swift 6 strict concurrency
    /// that global key must also be marked `nonisolated(unsafe)`
    /// -- one more layer of complexity unrelated to `TerminalFocus`'s own isolation mechanism than a hash table.
    ///
    /// The same conclusion as `terminal(in:)` (that one was changed to "look up the view tree on the spot" after stumbling on "remember the global current view"):
    /// **isolate per window, do not cache a global truth**.
    private static let renamingWindows = NSHashTable<NSWindow>.weakObjects()

    /// Whether `window` is renaming right now.
    ///
    /// This guard cannot be dropped: when double-clicking an **unselected** tab, the first click already changes the episode,
    /// and the episode rebuild goes through tmux round trips (capture-pane etc.), so it may well land only after the second click
    /// has already opened the rename field. Then the new view grabs focus as soon as it enters the window, the rename field
    /// is taken away the moment it appears, and the user cannot type at all.
    /// - Parameter window: `nil` counts as "not renaming" -- this is the case when `claim` gets a view that has not yet entered
    ///   a window, where "which one" cannot even be asked.
    static func isRenaming(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return renamingWindows.contains(window)
    }

    static func beginRenaming(_ window: NSWindow) {
        renamingWindows.add(window)
    }

    static func endRenaming(_ window: NSWindow) {
        renamingWindows.remove(window)
    }

    /// Find the current terminal view in `window`.
    ///
    /// **Look up the view tree on the spot, do not remember a global "who is current"**. Remembering via a registry was tried and was wrong: when an episode
    /// changes generation there is no guarantee about the order of "new view registers" and "old view deregisters"; when several view trees exist in one process
    /// (`swift test` is like that -- several suites each build windows) the registry gets written as nil or someone else's view.
    /// The view tree itself is the only source of truth, and is naturally isolated per window,
    /// so a lookup on the spot is never stale.
    static func terminal(in window: NSWindow?) -> NSView? {
        guard let root = window?.contentView else { return nil }
        return firstTerminal(in: root)
    }

    private static func firstTerminal(in view: NSView) -> NSView? {
        if view is FocusClaimingTerminalView { return view }
        for sub in view.subviews {
            if let found = firstTerminal(in: sub) { return found }
        }
        return nil
    }

    /// Hand keyboard focus to the terminal view of **one particular pane**.
    ///
    /// After splitting, `terminal(in:)`'s "first terminal in the tree" is no longer enough -- with N in one window,
    /// the first is most likely not the one the user wants. Keyboard focus movement (Cmd+Opt+arrow)
    /// and auto-focusing the new pane after a split both go through this.
    ///
    /// - Returns: whether it was really handed over. `false` = that pane's view is not rendered yet
    ///   (SwiftUI has not finished this frame) or has changed generation -- a silent no-op, with the next
    ///   `claimsFocusOnAppear` of `viewDidMoveToWindow` as the fallback.
    @discardableResult
    static func focus(paneID: String, in window: NSWindow?) -> Bool {
        guard let root = window?.contentView,
              let view = terminal(in: root, paneID: paneID) else { return false }
        return claim(view)
    }

    private static func terminal(in view: NSView, paneID: String) -> NSView? {
        if let terminal = view as? FocusClaimingTerminalView, terminal.paneID == paneID {
            return terminal
        }
        for sub in view.subviews {
            if let found = terminal(in: sub, paneID: paneID) { return found }
        }
        return nil
    }

    /// Called once when keyboard focus lands in the terminal from elsewhere (sidebar search field, rename field, a terminal newly created after switching session):
    /// when the setting "Switch to English input when entering the terminal" is on, the coordinator installs `KeyboardInputSource.selectASCIILayout` (owner decision, 2026-10-28).
    /// Clicking around between split panes does not count -- the user stays in the terminal, and the Chinese input they just switched to should not be replaced.
    /// The parameter is the terminal view that got focus (tests run in parallel and recognize only their own view). nil = do nothing (tests never install the real switch, so they never touch the developer machine's input method).
    static var onEnterTerminal: ((NSView) -> Void)?

    /// Make `terminal` the first responder.
    /// - Returns: whether focus was really obtained. Returns false when the view has not entered a window, or when its window is
    ///   renaming -- a silent no-op, no crash, no fight with the input field.
    @discardableResult
    static func claim(_ terminal: NSView) -> Bool {
        guard let window = terminal.window, !isRenaming(window) else { return false }
        // If it is already that one, do not go through resign/become again: in these two callbacks SwiftTerm
        // switches the cursor style and notifies the terminal of the focus change, and a wasted round is a visible flicker.
        if window.firstResponder === terminal { return true }
        let fromTerminal = window.firstResponder is FocusClaimingTerminalView
        let claimed = window.makeFirstResponder(terminal)
        if claimed && !fromTerminal { onEnterTerminal?(terminal) }
        return claimed
    }
}
