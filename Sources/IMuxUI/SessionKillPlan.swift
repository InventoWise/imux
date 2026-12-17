import Foundation
import TmuxCore

/// Two things to think through before terminating a session: **whether to move away first**, and
/// **what exactly will be destroyed**.
///
/// They are pure functions rather than code inside `IMuxSession` because both are judgments, not I/O:
/// a wrong judgment means, in one case, "iMux disconnects itself", and in the other "the user is tricked by an "Are you sure?"
/// into killing a whole room of processes"; both deserve to be pinned down on their own.
public struct SessionKillPlan: Equatable, Sendable {
    /// One window that will be terminated, used to list in the confirmation dialog.
    public struct DoomedWindow: Equatable, Sendable {
        public let name: String
        /// The foreground command of this window's active pane. Lets the user see "what is about to be killed",
        /// rather than an abstract number.
        public let command: String
    }

    /// Before acting, first switch the control client to this session. `nil` = no need to move.
    ///
    /// The only case that needs a move: **we are attached to the session being killed**.
    /// Without moving, `kill-session` takes our own control connection down with it -- what the user sees is
    /// "I clicked terminate and the whole app disconnected".
    public let switchToBefore: String?

    /// All windows that will be terminated. An empty array is legal (a session with no window at all
    /// does not exist in tmux, but the snapshot may be in an intermediate state).
    public let doomed: [DoomedWindow]

    /// - Returns: `nil` = this session is no longer in the snapshot, do nothing.
    ///   This is the case when it is killed externally while the dialog is open.
    public static func plan(sessionID: String,
                            snapshot: TmuxSnapshot,
                            attachedSessionID: String?) -> SessionKillPlan? {
        guard snapshot.sessions.contains(where: { $0.sessionID == sessionID }) else {
            return nil
        }

        let doomed = snapshot.windows(inSession: sessionID).map { window in
            let panes = snapshot.panes(inWindow: window.windowID)
            let active = panes.first(where: \.isActive) ?? panes.first
            // When the pane cannot be found, fall back to the "foreground process", never an empty string -- otherwise the dialog would show
            // a pair of empty quote marks; the safe direction is right but it looks bad (same handling as closing a tab in `ContentView`).
            return DoomedWindow(name: window.name,
                                command: active?.currentCommand ?? L10n.tr("foreground process", comment: "Fallback name of the running program"))
        }

        // A move is needed only when the one killed is exactly the one we are attached to.
        // Pick the landing spot by sorting by name and taking the first -- **a deterministic choice**, not relying on the array order in the snapshot:
        // that order comes from tmux's reply and is not necessarily stable under the same state, and "clicking terminate twice jumps to
        // different sessions" is a weirdness users would notice.
        let needsSwitch = attachedSessionID == sessionID
        let fallback = snapshot.sessions
            .filter { $0.sessionID != sessionID }
            .sorted { $0.name < $1.name }
            .first?.sessionID

        return SessionKillPlan(
            // When there is no other session to go to, do not move -- that is "the last session is gone" anyway,
            // accept the disconnection and go through the existing recovery panel (§33 / Phase 2).
            switchToBefore: needsSwitch ? fallback : nil,
            doomed: doomed)
    }
}
