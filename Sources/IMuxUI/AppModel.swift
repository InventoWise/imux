import Foundation
import Observation
import TmuxCore

public enum ConnectionStatus: Equatable, Sendable {
    case idle
    case connecting
    case connected(sessionName: String)
    case failed(String)
    /// tmux is not installed or is too old — a state the product needs to guide the user through (design doc §33),
    /// kept distinct from a generic connection failure because the fix differs (install tmux vs. retry). Carries a structured reason
    /// from which the recovery page gives copy-pasteable install / upgrade commands (`TmuxSetupAdvice`).
    case tmuxUnavailable(TmuxProblem)
    /// The tmux found differs in version from the running server and cannot connect (`TmuxVersionMismatch`).
    /// Yet another fix: continue with the tmux that matches the server, or restart the server after user confirmation.
    case versionMismatch(TmuxVersionMismatch)
    /// tmux is there, but there is no session to attach to.
    ///
    /// Kept separate from `.failed` for the same reason as `.tmuxUnavailable` — **the fix differs**:
    /// this is not an error but an empty state that needs guidance (§53 Case 0); the way out is to go to a terminal and run
    /// `tmux new -s <name>`, not to retry something that is bound to fail again (retrying is still allowed,
    /// because a session may just have been created elsewhere).
    /// This is the path taken after the user ends the last window and clicks "Reconnect" — it is the
    /// **most common** one and must not be reported as an error.
    case noSessions
}

@MainActor
@Observable
public final class AppModel {
    public private(set) var sessions: [TmuxSessionInfo] = []
    /// Sidebar groups (by `#{session_path}`). `sessions` is the flattened result.
    public private(set) var sections: [SessionSection] = []
    /// Home directory: when grouping, it and an empty path form one group, named `homeTitle`. Injectable in tests.
    let home: String
    /// Display name of the home-directory group (`SessionSection.localHomeTitle`, e.g. `tester@mac ~`).
    let homeTitle: String
    public private(set) var snapshot: TmuxSnapshot?
    /// The two halves of the selection. **Both are `private(set)`**: writes may only go through
    /// `select(windowID:)` / `select(sessionID:)` in this file, turning "write them as a pair" from a convention into a compiler guarantee.
    ///
    /// They used to be `public var`, so the library already had a second writer — `SessionSidebar`'s
    /// `List(selection: $model.selectedSessionID)` wrote only the session half directly.
    /// That one is harmless today (`apply()` fills in the window half), but the danger is that it is a **ready-made pattern**:
    /// any new view that copies it as `List(selection: $model.selectedWindowID)` bypasses the paired write,
    /// and the symptom (sidebar highlights B, terminal shows A) appears only after the next `apply()`,
    /// so a unit test can never catch it.
    public private(set) var selectedSessionID: String?
    /// The session to prefer the next time there is "no session selected yet": the one tmux remembers as last viewed at
    /// launch / reconnect (`BootstrapSession`). Cleared after one use — afterwards, when the selected session dies, fall back to the first sidebar entry.
    public var preferredSessionName: String?
    /// Purely local state (design doc §58.1 D1): which window the GUI is looking at,
    /// decoupled from tmux's session active window — looking is not selecting.
    ///
    /// What the main area shows (spec 2026-10-15 §1): the current window of the selected session.
    public private(set) var selectedWindowID: String?
    /// The windows on screen: exactly 0 or 1, namely `selectedWindowID` (spec 2026-10-15 §1).
    /// It stays an array so callers such as `WindowActivity` and the port panel, which judge "is it on screen" by set membership,
    /// need no change.
    public var visibleWindowIDs: [String] { selectedWindowID.map { [$0] } ?? [] }
    public private(set) var status: ConnectionStatus = .idle
    /// Sequence number of the last applied snapshot, used to drop snapshots that go backwards. See `TmuxSnapshot.sequence`.
    private var appliedSnapshotSequence: UInt64 = 0

    /// One-shot notice: the minimal feedback given to the user when a window operation (create / rename / close) fails
    /// (see `setNotice`). `nil` = no notice pending.
    public private(set) var notice: String?
    /// The self-clearing timer of `setNotice` — each call cancels the previous one and starts a new one,
    /// which is exactly how "setting again resets the timer" is implemented. Not tracked by `@Observable`
    /// (views do not need to, and should not, re-evaluate because an internal timer handle changed).
    @ObservationIgnored private var noticeClearTask: Task<Void, Never>?
    /// How long until `notice` clears itself. The default of 5 seconds is for production; tests inject a short interval
    /// so they can verify "clears on expiry" and "setting again resets the timer" without really waiting 5 seconds.
    @ObservationIgnored private let noticeDuration: Duration
    /// Generation counter of `setNotice` — incremented on every call; the clearing closure of `noticeClearTask` honors this
    /// generation rather than relying only on whether `Task.sleep` threw.
    ///
    /// This guard is not defensive redundancy: between `Task.cancel()` and `Task.sleep` there is a
    /// real race window — if the old timer's duration has already expired in **real time** (even if only
    /// "the wake-up continuation is already queued on the MainActor but has not run yet"),
    /// `cancel()` cannot catch up, `Task.sleep` returns normally instead of throwing `CancellationError`,
    /// and the old closure runs to the end and clears the message that was just set. The heavier the system load (the more tasks queued on the MainActor,
    /// the larger the scheduling delay), the easier this window is hit — it is not a theoretical corner case:
    /// while sharing the machine with other concurrently running Claude sessions, a 1-second timer was measured taking
    /// 2.6+ seconds from creation to actually being scheduled, enough for "cancel"
    /// to fail to catch "expiry". The generation guard is the same pattern as `connectionEpoch` /
    /// `selectionGeneration` in `IMuxSession.swift`: deciding "am I the latest one" cannot
    /// rely only on whether some await threw; it needs a ledger that increments with every new request.
    @ObservationIgnored private var noticeGeneration = 0

    public init(noticeDuration: Duration = .seconds(5), home: String = NSHomeDirectory(),
                homeTitle: String = SessionSection.localHomeTitle) {
        self.noticeDuration = noticeDuration
        self.home = home
        self.homeTitle = homeTitle
    }

    /// Pure state transition: applies a snapshot to the model. No I/O; testable synchronously.
    public func apply(_ snapshot: TmuxSnapshot) {
        // Backwards snapshots are dropped outright: `apply()` now drives the episode (reconciliation),
        // and applying old state would make visiblePaneID step back one → switch episode once →
        // the next snapshot switches it back, and the user sees the screen flash. At T2 apply only changed the model,
        // so this cost was invisible; T4 made it start driving the screen, so there must be a newer-vs-older criterion.
        // `>=` rather than `>`: hand-built snapshots all have sequence 0 and must not block themselves.
        guard snapshot.sequence >= appliedSnapshotSequence else { return }
        appliedSnapshotSequence = snapshot.sequence
        self.snapshot = snapshot
        // Group by start directory and sort by name within a group (`SessionSection`), so a change in tmux's return order does not make the list jump.
        // `sessions` is the sidebar's flattened order: ⌘1–9 / ⌃Tab match what is on screen.
        sections = SessionSection.group(snapshot.sessions, home: home, homeTitle: homeTitle)
        sessions = sections.flatMap(\.sessions)

        if let current = selectedSessionID,
           sessions.contains(where: { $0.sessionID == current }) {
            // Leave the session selection alone
        } else {
            // First time, or the selected session was killed externally — fall back to the first one.
            // The UI must not rest on something that does not exist.
            let preferred = preferredSessionName.flatMap { name in
                sessions.first { $0.name == name }
            }
            selectedSessionID = (preferred ?? sessions.first)?.sessionID
            preferredSessionName = nil
        }

        // Fallback rules for the window selection (spec §4):
        // 1) first time / invalid → active window; 2) killed externally → active window; 3) otherwise leave alone.
        if let sid = selectedSessionID {
            let valid = selectedWindowID.map { wid in
                snapshot.windows(inSession: sid).contains { $0.windowID == wid }
            } ?? false
            if !valid {
                selectedWindowID = activeWindow(in: sid)?.windowID
            }
        } else {
            selectedWindowID = nil
        }
    }

    /// Model-side entry point for switching session.
    ///
    /// Writing only the session half is **allowed** (consistent with the paired write of `select(windowID:)`):
    /// the next `apply()` fills in the window half for the new session via the §4 fallback rules.
    /// The point is that it is **one named entry point**, not `model.selectedSessionID = x` scattered around
    /// — the latter cannot stop someone from writing the symmetric mistake of "writing only the window half".
    /// - Parameter sessionID: nil = clear the selection (reached when a List deselects).
    public func select(sessionID: String?) {
        selectedSessionID = sessionID
    }

    /// Look at a window. The selection is a **(session, window) pair** and must be written as a pair.
    ///
    /// Writing only half is not as mild as "temporarily out of sync": the fallback rules of `apply()` validate this half against the other one.
    /// If `selectedSessionID` is still somewhere else (for example, the session switch blocked by the generation guard
    /// already wrote it synchronously), the next `apply()` finds "this window is not in this session",
    /// and by rule 2 moves the selection to that session's active window — sidebar highlights B, terminal shows A,
    /// and any apply of the reconciler triggers it, with no user action needed.
    ///
    /// So this is the sole write entry point of the selection: the window is the truth, the session is derived from it.
    public func select(windowID: String) {
        selectedWindowID = windowID
        // When the window cannot be found in the snapshot (just killed / not yet in the snapshot), leave the session alone:
        // guessing one only creates a new split; leave it to the next apply's fallback rules to clean up.
        if let owner = snapshot?.windows.first(where: { $0.windowID == windowID })?.sessionID {
            selectedSessionID = owner
        }
    }

    /// The active pane of the active window of a session.
    ///
    /// **Not the rendering baseline** — since Phase 2 rendering looks at `visiblePaneID` (the active pane of the window
    /// the GUI selected), decoupled from tmux's active window (§58.1 D1: looking is not selecting).
    /// This method is now used only by `SessionSidebar` to show a current-path line for each session,
    /// which wants exactly "the active pane this session itself considers", regardless of what the GUI is looking at.
    public func activePane(in sessionID: String) -> TmuxPaneInfo? {
        guard let snapshot else { return nil }
        let windows = snapshot.windows(inSession: sessionID)
        guard let window = windows.first(where: { $0.isActive }) ?? windows.first else {
            return nil
        }
        let panes = snapshot.panes(inWindow: window.windowID)
        return panes.first(where: { $0.isActive }) ?? panes.first
    }

    /// All panes of all windows of a session (for the memory total, spec 2026-10-16-imux-memory-design §3.1).
    func paneIDs(in sessionID: String) -> [String] {
        snapshot?.panes.filter { $0.sessionID == sessionID }.map(\.paneID) ?? []
    }

    public func tabs(in sessionID: String) -> [TmuxWindowInfo] {
        snapshot?.windows(inSession: sessionID) ?? []
    }

    public func activeWindow(in sessionID: String) -> TmuxWindowInfo? {
        let windows = snapshot?.windows(inSession: sessionID) ?? []
        return windows.first(where: { $0.isActive }) ?? windows.first
    }

    public func activePane(inWindow windowID: String) -> TmuxPaneInfo? {
        guard let snapshot else { return nil }
        let panes = snapshot.panes(inWindow: windowID)
        return panes.first(where: { $0.isActive }) ?? panes.first
    }

    /// The pane that should be visible right now: the active pane of the selected window.
    /// The baseline for episode reconciliation (T2) and the SwiftUI identity key (T3) both go by it.
    public var visiblePaneID: String? {
        selectedWindowID.flatMap { activePane(inWindow: $0)?.paneID }
    }

    public func setStatus(_ status: ConnectionStatus) {
        self.status = status
    }

    /// Sets a one-shot notice that clears itself after `noticeDuration` (default 5 seconds);
    /// calling again before then **resets** the timer, so "a new message has just appeared
    /// and is cleared early by the old timer left over from the previous one" cannot happen.
    ///
    /// Why it exists (minimal T4 version; no full error system before Phase 4): window operations
    /// (create / rename / close) used to swallow failures with `try?`, and in the UI "rename failed" and
    /// "rename succeeded" looked identical — the name unchanged and no feedback, leaving the user to
    /// wonder whether they had slipped and missed the click. No severity levels, no actionable advice, no history here;
    /// only the minimal closed loop of "an action was taken, it failed, the user knows".
    public func setNotice(_ message: String) {
        notice = message
        noticeGeneration += 1
        let generation = noticeGeneration
        noticeClearTask?.cancel()
        noticeClearTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // `try?` rather than `do/catch` + `return`: whether it threw early because of cancellation, or
            // returned normally by hitting the "cancel cannot catch up with expiry" window described in the doc comment above, both must
            // reach the generation check below — the handling is the same in both cases (if this is not the current generation,
            // do nothing), so there is no need to branch here.
            try? await Task.sleep(for: self.noticeDuration)
            guard self.noticeGeneration == generation else { return }
            self.notice = nil
        }
    }

    /// When the connection drops, empties the model so the next connection starts from the initial state.
    ///
    /// Three concrete consequences of not clearing:
    /// 1. The UI keeps a whole set of things that no longer exist — windows in the main area that cannot be clicked, a session in the sidebar
    ///    that has disappeared. The user sees "the UI is still there but nothing responds".
    /// 2. After reconnecting, the new snapshot is layered on top of the wreckage: `selectedWindowID` still points at the old server's
    ///    window id, and the fallback rule of `apply()` (rule 2) finds "this window is not in
    ///    this session" and moves the selection — where the selection lands depends on the wreckage, not on the new state.
    /// 3. `selectedSessionID` going to nil is also the hook that makes the GUI restart the episode:
    ///    `RootView`'s `.task(id: selectedSessionID)` re-runs only when the id **changes**;
    ///    without clearing, the id after reconnecting may be identical (a new server's session ids start from $0 again),
    ///    that task will not re-run, and the first episode never starts.
    ///
    /// Deliberately **does not** touch `status`: clearing and "what state are we in now" are two separate things; the callers (disconnect,
    /// the pre-clean before reconnecting) each need to write a different state.
    ///
    /// Deliberately **does not** touch `notice` either: unlike the three things cleared above, `notice` is not wreckage that
    /// hangs around indefinitely — it carries its own `noticeDuration` (default 5 seconds) self-clearing timer,
    /// the cost of leaving it is naturally capped. And its content is mostly related to "why we reset" itself:
    /// by the time `noteControlClientExit` gets here, the last notice is very likely
    /// "xxx failed: the connection to tmux may have dropped" — still valid information for the user, not
    /// stale baggage to wipe.
    ///
    /// (Correction: an earlier version also gave a second reason here — "clearing only `notice` would let an old timer
    /// clear the next freshly set notice after the reset". On verification this **does not hold**:
    /// `noticeGeneration` increases monotonically, so when the old timer wakes its generation no longer matches,
    /// and `setNotice` first of all calls `noticeClearTask?.cancel()`. Each of the two lines of defense
    /// independently rules that scenario out. Keeping a reason that does not hold is worse than having none — it makes
    /// the next reader think there is a pitfall here and steer around it. The conclusion is unchanged; only the reason above remains.)
    public func reset() {
        sessions = []
        snapshot = nil
        selectedSessionID = nil
        selectedWindowID = nil
        preferredSessionName = nil
        // In production the snapshot sequence is the uptime monotonic clock (see `TmuxSnapshot.fetch`), which across connections
        // only increases, so not clearing it would not block a new snapshot after reconnecting — it is cleared so that after the reset
        // we really are in the initial state: hand-built snapshots all have sequence 0 (see the default of `TmuxSnapshot.init`),
        // and keeping the old value would drop them all.
        appliedSnapshotSequence = 0
    }
}
