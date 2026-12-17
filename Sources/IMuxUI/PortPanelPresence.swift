import AppKit
import Foundation

/// What should happen when the ports view is "present": start polling; stop when absent.
///
/// The ports view now replaces the terminal area (spec 2026-10-16-imux-port-view-design §3.2); the `resizeHost` that used to "widen the
/// window when the right sidebar opens" was deleted along with the right sidebar.
///
/// **It replaces `PortInspectorWindowController`** (after the panel moved from a standalone `NSWindow` into the main window's
/// right sidebar, that type disappeared entirely). The move also eliminated a fragile link: `IMuxSession.jump`
/// relies on `NSApp.mainWindow` to find the window hosting the terminal, and once a standalone panel window became main it would
/// displace it -- the old code explicitly overrode `canBecomeMain = false` for this. The panel is now in the same tree as the terminal view,
/// and this race no longer exists.
///
/// **But two things must be kept as they were; they are the easiest to lose along with the window controller:**
///
/// 1. **Explicitly stop polling on teardown.** Setting only `onPanelOpenChanged` to nil is not enough -- that only removes
///    "who manages the switch from now on"; it does not retroactively cancel a polling Task already running. Without this step, that Task
///    becomes an orphan spinning: every `pollInterval` (4 seconds in production) one round of lsof + ps, with no UI watching,
///    and no code path able to stop it again. This repo has an existing memory of this: a load generator without its own time limit
///    becomes an orphan spinning -- the same shape.
/// 2. **Pause polling when the window is occluded.** The old implementation watched the panel window's own `occlusionState`;
///    the panel no longer has its own window, so the equivalent is the **host window's** visibility. Without this, after the user
///    minimizes iMux, lsof keeps running every 4 seconds until the app quits.
@MainActor
final class PortPanelPresence {
    private let model: PortForensicsModel
    private weak var host: NSWindow?
    private var occlusionObserver: NSObjectProtocol?

    init(model: PortForensicsModel) {
        self.model = model
        model.onPanelOpenChanged = { [weak self] open in
            guard let self else { return }
            // Opening the panel while occluded must not start polling either -- nobody can see it.
            model.setPollingEnabled(Self.shouldPoll(panelOpen: open, hostVisible: isHostVisible))
        }
    }

    /// Called once after the view layer obtains the host window. May be called with `nil` (tests, or the view is not in a window yet).
    func attach(to window: NSWindow?) {
        guard window !== host else { return }
        removeOcclusionObserver()
        host = window
        guard let window else { return }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.model.setPollingEnabled(
                        Self.shouldPoll(panelOpen: self.model.isPanelOpen,
                                        hostVisible: self.isHostVisible))
                }
            }
    }

    func teardown() {
        // Order matters: stop polling first, then tear down. Reversed, after teardown nobody can stop it anymore.
        model.setPollingEnabled(false)
        model.onPanelOpenChanged = nil
        removeOcclusionObserver()
        host = nil
    }

    /// Whether to poll. **Extracted as a pure function only so it can be pinned down**: real occlusion events are driven by
    /// WindowServer (`NSWindow.occlusionState` is read-only and cannot be produced in the test process), so the "wiring" half
    /// can still only be accepted manually; but the criterion "poll only when both conditions hold" itself should not be exempted with it --
    /// without the `hostVisible` half, after iMux is minimized lsof keeps running every 4 seconds until the app quits.
    static func shouldPoll(panelOpen: Bool, hostVisible: Bool) -> Bool {
        panelOpen && hostVisible
    }

    private var isHostVisible: Bool {
        // With no host window, count as "visible": that is the transitional state where the view is not yet in a window (and the test environment),
        // counting as invisible would skip the check the instant the panel opens, and the user sees an empty panel.
        guard let host else { return true }
        return host.occlusionState.contains(.visible)
    }

    private func removeOcclusionObserver() {
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
        }
        occlusionObserver = nil
    }
}
