import AppKit
import Foundation
import PortForensics
import TmuxCore

/// The half of port forensics that needs tmux.
extension IMuxSession {
    /// `pane_pid` → pane. The lookup table for ownership inference.
    func panePIDIndex() -> [Int32: TmuxPaneInfo] {
        guard let panes = model.snapshot?.panes else { return [:] }
        return Dictionary(panes.filter { $0.panePID > 0 }.map { ($0.panePID, $0) },
                          uniquingKeysWith: { a, _ in a })
    }

    func sessionNameIndex() -> [String: String] {
        Dictionary(model.sessions.map { ($0.sessionID, $0.name) }, uniquingKeysWith: { a, _ in a })
    }

    /// Jump to the pane that holds the port: switch session, switch tab, give it focus.
    ///
    /// The selection is a (session, window) pair and goes through `select(windowID:)`, the sole write entry
    /// (see the comment on `AppModel.select(windowID:)`); pane focus is given to the group separately.
    ///
    /// Focus has two halves and both must be written: `focusPane` (which contains `paneGroup.focus`) is only the logical focus, while keyboard focus (first
    /// responder) has to go through `TerminalFocus.focus(paneID:in:)` — exactly the same technique as the
    /// `.moveFocus` branch of `ContentView.handlePaneShortcut`.
    /// If only the first half is done, the most common failure is **deterministic**: when another pane in the same tab
    /// holds the port, `select(windowID:)` hits the idempotence guard and returns directly (the window did not change),
    /// no episode switch, no new view is built, and keyboard focus stays where it was — the panel window stays open as usual,
    /// the screen still shows the original pane, but the keys the user presses next still land in the original pane.
    ///
    /// **When `window` takes the injected path both halves can be tested**, tests see `syncGroupForgetsRemovedPane`/
    /// `performJumpMovesFocusToTargetPane`/`wrongWindowIsSilentNoOp`：
    /// `paneGroup.focus(_:)` requires the paneID to already be in the grid's geometry (`grid.rect(paneID)
    /// != nil`), but that geometry need not come from a real tmux connection — `model.apply(fake snapshot)` +
    /// `syncGroup(windowID:)` can fill it in with zero connections. The `TerminalFocus.focus` half
    /// does not need `NSApp.keyWindow` either: what really consumes `window` is `performJump`,
    /// and a test can pass in an off-screen `NSWindow` directly — `TerminalFocusTests` has already shown
    /// that `makeFirstResponder` needs neither a key window nor `orderFront`.
    ///
    /// **But what production actually takes is the default value below, and that path cannot be tested automatically**: the sole call site of `onJump`
    /// is the button of `PortDetailView.actions()`.
    ///
    /// **This default used to be fragile and is no longer, because the structure changed, not because this line was fixed.**
    /// The port panel was once a standalone `NSWindow`: the moment the user clicked the button `NSApp.keyWindow` was the panel
    /// window itself, whose view tree has only `PortInspectorView` and no
    /// `FocusClaimingTerminalView`, so `TerminalFocus.focus` silently returned false — the UI
    /// said it had jumped, while keyboard focus did not move at all. The fix then was to read `NSApp.mainWindow`
    /// and have the panel window override `canBecomeMain = false`, actively giving up the contest for this identity.
    ///
    /// The port view now occupies the main area and replaces the terminal area (`PortsView`, spec 2026-10-16-imux-port-view-design),
    /// **in the same tree as the terminal view** (the terminal is only hidden, and `onJump` closes the port view first and then switches); that identity contest structurally no longer exists, and that override was deleted together with
    /// `PortInspectorWindow.swift`.
    ///
    /// **The half that still cannot be fully covered**: `NSApp.mainWindow` may be `nil` (the app is inactive, the main window
    /// minimized), and `TerminalFocus.focus` for `window == nil` silently `return false`.
    /// That half depends on the app's overall activation state, which is not something this one default argument can govern.
    ///
    /// This path **still has no automated coverage and relies on manual acceptance as the backstop**, and it is one level worse than "untestable":
    /// **evaluating this default argument bare in a test process kills the whole process on the spot**.
    ///
    /// Mechanism (measured this round; what the previous version wrote, "this property is always `nil` in a test process and the guard would
    /// short-circuit", was wrong): `NSApp` has type `NSApplication!`, and at process start it is
    /// `nil`, so evaluating `NSApp.mainWindow` then force-unwraps a `nil` IUO →
    /// `Fatal error: Unexpectedly found nil while implicitly unwrapping an
    /// Optional value`. **Constructing any `NSWindow` initializes `NSApp`**
    /// (measured: before construction `NSApp` is nil, after it non-nil), and from then on `NSApp.mainWindow`
    /// is safe and indeed reads `nil` — in a test process there is no activated app, and no window
    /// becomes main. In other words whether this default argument is fatal depends on **whether anyone earlier in the same test process
    /// built a window**, and swift-testing runs in parallel in no fixed order: a test that wants to call
    /// `jump(to:)` directly without passing `window` is a landmine, do not write it. Tests always pass the window explicitly
    /// (`performJump(windowID:paneID:in:)` was split out for exactly this).
    ///
    /// See the comment on `wrongWindowIsSilentNoOp` in `PortFlowTests.swift` — what it pins
    /// is the failure mode itself, not the correctness of this one default value; the acceptance criterion is manual acceptance **W11b**.
    ///
    /// This method itself is still fire-and-forget (`onJump` is a synchronous closure and cannot be made `async`),
    /// and the core logic is split into `performJump`, which tests `await` directly, with no need to guess
    /// "when does this Task finish" — a timing with no synchronization point.
    func jump(to attribution: PortAttribution,
             in window: NSWindow? = NSApp.mainWindow) {
        guard case .pane(_, _, let windowID, _, let paneID) = attribution else { return }
        Task { @MainActor in
            await performJump(windowID: windowID, paneID: paneID, in: window)
        }
    }

    /// The awaitable core split out of `jump(to:in:)`. See the doc comment of `jump`.
    func performJump(windowID: String, paneID: String, in window: NSWindow?) async {
        // `show` first writes the session half as a pair and then starts the episode. Without it, the keyboard focus that follows
        // (`TerminalFocus.focus`) would be given to a pane that is about to vanish from the screen — the port panel itself
        // may already be closed, with no one watching the focus bounce back.
        await show(windowID: windowID)
        // The target may be hidden by zoom: `focusPane` first has tmux restore.
        focusPane(paneID)
        TerminalFocus.focus(paneID: paneID, in: window)
    }
}
