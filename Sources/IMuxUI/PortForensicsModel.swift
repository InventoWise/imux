import Foundation
import Observation
import PortForensics
import TmuxCore

/// The attribution conclusion for a port holder.
public enum PortAttribution: Equatable, Sendable {
    case pane(sessionID: String, sessionName: String,
              windowID: String, windowIndex: Int, paneID: String)
    /// There is a tmux server on the chain, but under it there is no pane **known** in our snapshot.
    ///
    /// This statement stops here and must not go further: the function cannot get the information of "which server we are connected to"
    /// (neither `panePIDs` nor `sessionNames` contains the server pid), so there are
    /// two real causes, and it cannot tell them apart: it **may** be a server on another socket,
    /// or it **may** be this very server, with the pane just created and the snapshot not caught up yet (commands like `pnpm dev`
    /// often start listening immediately, faster than the next snapshot). It is far more precise than a vague "not in iMux",
    /// but it does not equal "definitely another server".
    case otherTmuxServer
    case docker(DockerContainer)
    case dockerUnreachable(String)
    /// The parent chain reached the root without touching any known pane: a daemonized service (`ppid == 1`),
    /// or one that was never started from a pane. **This one is a true statement; do not merge it with the one below**:
    /// it rests on "the process tree was obtained and the chain was walked to the end".
    case unattributed
    /// There is no usable process tree, so there is no parent chain to speak of. **Two causes, different criteria, same conclusion**
    /// (`look()` unifies them, and the two guards in `checkIdentity` are written along the same split):
    /// ① `PortInspector.processTree()` returned `nil`: the probe did not succeed (timed out / did not start
    /// up), which is a definite signal; ② the probe ran but **parsed not a single entry** (an empty dictionary):
    /// a real `ps -axo` lists at least a bunch of system processes, so that looks more like "output format not recognized".
    ///
    /// This case did not exist before, and both situations masqueraded as `.unattributed`, so the panel would deterministically
    /// announce "not under any pane (may be daemonized)": turning "do not know" into a definite conclusion
    /// is exactly what this feature's discipline is meant to block.
    case attributionUnavailable
}

/// Pure function: parent chain + pane_pid set → attribution.
///
/// Only IMuxUI can do this step: `PortForensics` does not **depend on** `TmuxCore`/SwiftUI
/// (it has tmux vocabulary of its own, such as `ProcessTree.isTmuxServer` and `PortConflictSignal.paneID`,
/// so it cannot be said to "not know tmux"), and `TmuxCore` does not know process trees.
///
/// Keep it a plain `enum` with `static func`, and **do not** add `@MainActor`: Task 1 measured in
/// `PortConflictDetector` the cost of a `@MainActor` isolation context on the hot path of higher-order functions + closure
/// literals (numbers and causes are in that file's comments, not repeated here, to avoid generalizing a conclusion measured on only
/// one call shape into an assertion about `filter`/`reduce`). This is a simple
/// `for` loop, but keeping the type free of isolation annotations avoids someone later adding a higher-order function
/// and silently stepping into the same pit.
public enum PortAttributor {
    public static func attribute(chain: [ProcessFacts],
                                 panePIDs: [Int32: TmuxPaneInfo],
                                 sessionNames: [String: String]) -> PortAttribution {
        for facts in chain {
            if let pane = panePIDs[facts.pid] {
                return .pane(sessionID: pane.sessionID,
                             sessionName: sessionNames[pane.sessionID] ?? pane.sessionID,
                             windowID: pane.windowID, windowIndex: pane.index,
                             paneID: pane.paneID)
            }
            // Reached tmux but did not hit our set: a server on another socket,
            // or the snapshot has not caught up; neither can say who it is, see the docs of `.otherTmuxServer`.
            if ProcessTree.isTmuxServer(facts) { return .otherTmuxServer }
        }
        // The parent chain is broken (daemonized) or it is not under any pane at all. **Do not guess from things like cwd**:
        // the price of a wrong guess is that you follow it and kill something in another pane.
        return .unattributed
    }
}

@MainActor
@Observable
public final class PortForensicsModel {
    public struct Entry: Equatable, Identifiable {
        public let listener: Listener
        public let commandLine: String?
        public let startedAt: String?
        public let chain: [ProcessFacts]
        public let attribution: PortAttribution
        /// Whether this listener is Docker's port-forwarding process (`DockerOutput.isDockerProxy`).
        ///
        /// **It must be a separate field; the UI must not look at `attribution`**: the model side already knows
        /// this fact (it is exactly the criterion for "whether to ask `docker ps`"), but
        /// asking docker has three outcomes, and only `.container` is written into `attribution`:
        /// `.dockerButUnreachable` (daemon not started / docker CLI not on the candidate paths)
        /// and `.notDocker` (this port has no matching container) both leave `attribution` at a value of the
        /// `.unattributed` kind, and the UI would then offer the entire kill button set.
        /// Yet the type documentation of `DockerOutput` is explicit: **killing Docker's forwarding process is wrong**,
        /// that is not your service but Docker itself, and `com.docker.backend` happens to run as the current
        /// user (`canTerminate` is true), so the button would really appear and `KillGuard` would let it through.
        public let isDockerProxy: Bool
        /// The process's working directory (the "Directory" field in the port view detail, spec 2026-10-16-imux-port-view-design §3.4).
        /// For display only; nil if it cannot be obtained.
        public var cwd: String? = nil
        public var id: Int32 { listener.pid }
        /// Only your own processes get the "Kill process" button. Killing across users gives EPERM: the UI therefore replaces
        /// that button with "fill in / copy `sudo kill`" (`PortInspectorView.actions`),
        /// leaving no `kill` button that fails silently.
        public var canTerminate: Bool { listener.user == NSUserName() }
        /// The identity recheck of this one **can only compare the command name, not the start time**.
        ///
        /// `KillGuard.stillMatches` falls back to
        /// pid/user/command-name substring matching when `capturedStartedAt == nil` (see that method's docs), and `capturedStartedAt`
        /// is the `startedAt` here: if the `ps -o lstart=` probe in `look()` hiccups once
        /// it is `nil`. That is, this feature's most central line of defense (restart the dev server →
        /// pid reuse → the command line still contains `node`) is **degraded** at this moment. The fallback behavior itself is kept
        /// (refusing outright without that signal would make the feature unusable whenever the probe hiccups once), but the degradation must
        /// be stated before the user presses it: `PortInspectorView` shows it at the inline confirmation step.
        public var identityCheckIsDegraded: Bool { startedAt == nil }
    }

    public struct Report: Equatable, Identifiable {
        public let port: Int
        public let outcome: ProbeOutcome
        public let entries: [Entry]
        public var id: Int { port }
    }

    /// The result of the automatic recheck after `terminate(_:force: false)` succeeds. Three states, not two:
    /// `.stillRunning` → the panel offers the force-kill (SIGKILL) entry; `.exited` → no entry offered,
    /// the text says "exited"; `.unknown` → the probe itself failed (`processTree()`/
    /// `startedAt(pid:)` timed out), and we **do not know** whether the process is still there: then we must neither say
    /// "exited" (Task 3 reworked "turning a timeout into 'nobody holds it'" once, and this is its mirror on the escalation
    /// path: "turning a timeout into 'exited'", again treating not knowing as knowing), nor
    /// offer the force-kill button. Two of the three states offer no button, and only `.stillRunning` does.
    public struct ForceKillRecheck: Equatable, Sendable {
        public let pid: Int32
        public let outcome: Outcome

        public enum Outcome: Equatable, Sendable {
            case stillRunning
            case exited
            case unknown
        }
    }

    public private(set) var banner: PortConflictSignal?
    /// The full list for the port view (spec 2026-10-16-imux-port-view-design §3.3).
    public let listing = PortListingModel()
    /// The row expanded in the port view; nil = all collapsed. Written by `openPanel(port:)`, and `report` is its detail.
    public private(set) var selectedPort: Int?
    /// The term to fill into the port view's filter field: when opened from the port-conflict banner / sidebar it is that port (owner decision, 2026-10-25: after opening it should
    /// filter straight to that port's listeners, without the user retyping it). The view fills it in and clears it on receipt; in-row clicks do not go through here and do not change the filter.
    public var pendingFilter: String?
    public private(set) var report: Report?
    public private(set) var isLooking = false
    /// Whether the panel (an independent window on the right) should be open.
    ///
    /// **`private(set)`**: writes can only go through `openPanel(port:)` / `closePanel()`.
    /// After it became a real window rather than a sheet there are **two** writers here: the user clicks "View"
    /// to open the window, and the user clicks the window's close button to close it, and the latter comes back from the AppKit side.
    /// Giving each its own named entry turns "state out of sync with the window" from a convention into a compiler guarantee.
    /// (The same technique: see the comment on `AppModel.selectedWindowID`.)
    public private(set) var isPanelOpen = false

    /// Notify the window layer when the panel's open/closed state changes.
    ///
    /// **`false` is sent only on a real change**: on receiving `false` the window layer closes the window, and closing the window in turn
    /// makes the window layer call `closePanel()`; without both "send only on change + `closePanel` idempotent",
    /// it is an endless back-and-forth loop.
    ///
    /// **`true` is different: `openPanel` sends it every time, even when the panel is already open (review H1).**
    /// When the user clicks "View" on the hint bar or presses Cmd+Shift+P, what they want is "bring the panel in front of me", not "flip
    /// a boolean". When the panel is minimized or covered by the main window (manual acceptance W8 explicitly treats being covered as the expected
    /// state), the `guard isPanelOpen != open` at the top of `setPanelOpen` would swallow this click
    /// entirely: the window does not come out, polling does not resume (the only thing that can restart polling is
    /// `windowDidChangeOcclusionState`, and visibility has not changed at this moment), yet `openPanel`
    /// has already cleared the hint bar and replaced `report` with the new port: "click once, the thing is gone, no way back",
    /// exactly the failure this move to a persistent window was meant to eliminate. Sending `true` repeatedly does not constitute the endless
    /// loop above: the receiver `PortPanelPresence` only does `setPollingEnabled(true)` plus "widen the host
    /// window once", both idempotent (the widening is guarded against repeats by `grownForPanel`), and it
    /// **does not write back to the model's panel state**: the only thing that writes `isPanelOpen` is this type's own
    /// `setPanelOpen`.
    ///
    /// **After the panel moved into the main window's right sidebar, the purpose of "resending true" narrowed a little, but did not disappear.**
    /// It used to also bring a covered / minimized panel window in front; now the panel has no window of its own,
    /// and what remains is to **make polling re-check immediately** (`setPollingEnabled(true)` checks first and then enters
    /// the loop): when the user clicks "View" they still want a conclusion from this moment, not from four seconds ago.
    @ObservationIgnored public var onPanelOpenChanged: ((Bool) -> Void)?
    /// **The moment the current `report` was produced.** Three rules, and the third was caught by the final re-review N1,
    /// missing in the previous version (the previous version said "always written together with `report`, or not written together", which was false):
    /// ① when `look` writes `report` it writes here too; ② when a background refresh meets a "don't know" outcome neither
    /// is written; ③ **when `openPanel` changes port and clears `report`, this is not cleared**: in the whole file there are only
    /// two assignments to it and **zero clears**, checkable with one grep. So **`report == nil &&
    /// lastUpdated != nil` is a reachable state**, and the sole reason for the `model.report != nil` guard in `PortInspectorView.header`
    /// (added by the re-review's Important-2) is exactly this.
    ///
    /// **When review I2 amended this sentence from "last successful look" to "finished checking (including failed)", it was
    /// right at the time** (back then every `report =` assignment wrote here too); **now the rule changed,
    /// it is not a return to the original wrong sentence**. **Nor can it be read as "last successful check"**: a foreground refresh writes
    /// in every outcome: when the probe times out `report` is replaced with `.probeUnavailable(reason:)` and this is stamped new too,
    /// and that "failed" result really is the conclusion produced at that moment, so the two are consistent.
    ///
    /// The reason for its existence is not looks: after polling, the user sees a conclusion that is "maybe a few seconds old, maybe a few minutes old",
    /// and this feature's output gets used to kill processes. Without a timestamp the user cannot tell "checked, unchanged"
    /// from "not checking at all"; and with a stopped timestamp that nobody explains, they cannot tell "stopped" from "the UI
    /// is dead": the latter half is supplied by `lastProbeFailure`.
    public private(set) var lastUpdated: Date?
    /// The reason given when the most recent **background refresh** could not produce a conclusion; cleared to `nil` when it can.
    ///
    /// When a background refresh gets a "don't know" outcome it no longer overwrites `report` (review H2, see that paragraph in `look`),
    /// so the conclusion on screen sits at an ever older timestamp: this field is the sentence that must be said aloud:
    /// without it the user sees a panel that looks entirely normal, with only the time no longer advancing.
    /// **Written only by background refresh**: any foreground outcome replaces `report` faithfully (the `.probeUnavailable`
    /// one itself says "Probe unavailable: <reason>"), and that path clears this field, not saying
    /// the same thing twice.
    public private(set) var lastProbeFailure: String?
    /// Keeps only the most recent recheck result, and **four places** displace/clear it (review M-c correction: the previous version
    /// said "three places" and listed only three, missing the `terminate(_:force: true)` one, and the completeness of this list
    /// is itself load-bearing, see the next paragraph): ① the start of `look()`, **foreground only** rechecks (after review I1
    /// it no longer "clears regardless of foreground/background", otherwise background polling would interrupt this trunk operation SIGTERM → SIGKILL
    /// every `pollInterval`, details in the comment in `look()`); ② the end of `look()`
    /// clears precisely according to whether the pid is still in the new result (see `clearForceKillRecheckIfPidGone`);
    /// ③ after `terminate(_:force: true)` has sent SIGKILL (once done no entry is offered any more);
    /// ④ the start of `scheduleForceKillRecheck` itself (covering the path "click kill process once more").
    /// **These clearing points are one of the key preconditions of safety**: `openPanel(port: nil)`
    /// (Cmd+Shift+P manual reopen) does **not** clear this field; it is safe purely because
    /// on that path `report` is set to `nil`, and `PortInspectorView.actions` cannot reach any
    /// line of code that reads `forceKillRecheck`. If someone later makes the very natural improvement "reopening the panel keeps the last
    /// result" and keeps `report` too, the stale `forceKillRecheck` hanging here
    /// would surface together with a SIGKILL button pointing at an old pid:
    /// at that point a clear must be added here, and one must not assume that "no clearing code written" means "no such pit".
    public private(set) var forceKillRecheck: ForceKillRecheck?

    /// "Jump to that pane" is wired in by IMuxSession: this type does not know tmux,
    /// only that "someone can do this thing". (`onTypeIntoFocusedPane`, "fill the command into the terminal",
    /// has been deleted: no UI in the port view calls it.)
    public var onJump: ((PortAttribution) -> Void)?

    @ObservationIgnored private let detector: PortConflictDetector
    @ObservationIgnored private let inspector: PortInspector
    @ObservationIgnored private let terminator: any ProcessTerminator
    /// Not a `let`: `IMuxSession.init` can only connect the real closure capturing
    /// `[weak self]` after `self` is fully initialized (a requirement of two-phase initialization, see the comment on that `init`),
    /// so when constructing this model a placeholder closure capturing nothing is given first. The same precedent
    /// of "assignable after init" as `onJump`.
    @ObservationIgnored var panes: () -> [Int32: TmuxPaneInfo]
    @ObservationIgnored var sessionNames: () -> [String: String]
    @ObservationIgnored private var lookTask: Task<Void, Never>?
    /// How long to wait after SIGTERM is sent before checking again. Injectable: 3 seconds in production, and tests take a
    /// short interval to trade for speed, so they need not really wait 3 seconds (precedent: `AppModel.noticeDuration`).
    ///
    /// **Only half of the precedent is borrowed**: `AppModel.setNotice` is also paired with an incrementing
    /// `noticeGeneration` epoch guard, which is not carried over here: that epoch guard blocks
    /// the real race where "`cancel()` cannot catch up with expiry" (the old timer has already expired in real time,
    /// the cancel signal has not yet taken effect, `try? await Task.sleep` returns normally rather than throwing,
    /// so the old closure runs all the way through). `scheduleForceKillRecheck` does not rely on this single thing, "whether `sleep`
    /// throws": after `sleep` it explicitly checks `Task.isCancelled` twice
    /// (rather than assuming cancellation always makes `sleep` throw), and between the second check and the real assignment of
    /// `forceKillRecheck` there is **no suspension point**: as long as the old task reaches the second
    /// guard without being judged cancelled, the next step is purely synchronous and cannot be cut in on by a new task
    /// in the middle. These two points together already block the kind of race `noticeGeneration` is meant to block,
    /// and adding another layer of epoch counting would buy nothing.
    @ObservationIgnored private let forceKillRecheckDelay: Duration
    @ObservationIgnored private var forceKillRecheckTask: Task<Void, Never>?
    /// Polling interval. Injectable: 4 seconds in production, and tests take a short interval to trade for speed, so they need not really wait
    /// (precedent: `AppModel.noticeDuration`, this type's `forceKillRecheckDelay`).
    @ObservationIgnored private let pollInterval: Duration
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    public init(inspector: PortInspector,
                terminator: any ProcessTerminator,
                panes: @escaping () -> [Int32: TmuxPaneInfo],
                sessionNames: @escaping () -> [String: String],
                detector: PortConflictDetector = PortConflictDetector(),
                forceKillRecheckDelay: Duration = .seconds(3),
                pollInterval: Duration = .seconds(4)) {
        self.inspector = inspector
        self.terminator = terminator
        self.panes = panes
        self.sessionNames = sessionNames
        self.detector = detector
        self.forceKillRecheckDelay = forceKillRecheckDelay
        self.pollInterval = pollInterval
    }

    public func observe(pane: String, bytes: [UInt8]) {
        guard let signal = detector.observe(pane: pane, bytes: bytes) else { return }
        banner = signal
    }

    public func dismissBanner() { banner = nil }
    public func forget(pane: String) { detector.forget(pane: pane) }

    /// Opening the panel when the port is unknown = landing on manual input. The part the automatic path misses is caught here.
    ///
    /// **A real gap confirmed by measurement in Task 3 review C1**: when reopening with a changed port, the old
    /// `report` must be cleared first, and only then `isPanelOpen` flipped. The original order had `setPanelOpen(true)` first:
    /// it synchronously triggers `onPanelOpenChanged(true)`, the window layer's `show()` synchronously calls `setPollingEnabled(true)`
    /// in that callback, and this step comes **before** the `scheduleLook(new port)` that this method is about to
    /// start. The first round of the polling loop started by `setPollingEnabled` reads `self.report?.port`, and at this moment it is still the stale
    /// value left from the **previous port** (`report` has not yet been cleared / replaced), so a background look was scheduled for the old port; the
    /// `lookTask?.cancel()` at the start of `scheduleLook` then cancels the foreground look for the new port that this method starts next,
    /// and the new port's result is dropped directly by `guard !Task.isCancelled` in `look()`.
    /// and the new port's result is dropped directly by `guard !Task.isCancelled` in `look()`.
    /// Net effect: when the panel opens it shows the process list and timestamp of the **previous port**, plus
    /// action buttons like "Kill process" and "Go to pane", and this output is used to kill processes.
    ///
    /// **The review explicitly verified that adjusting the order of `scheduleLook`/`setPanelOpen` is not enough**:
    /// the first polling round still reads the not-yet-overwritten old `report`, and likewise cancels the new look along with it.
    /// The real fix is to clear `report` **before** flipping `isPanelOpen`, whenever the port really changed,
    /// so the first polling round runs into `report == nil` and just skips
    /// that round (the loop body of `setPollingEnabled` wraps the look step in
    /// `if let port = self.report?.port { ... }`; when `report` is `nil`
    /// this section is skipped and falls through to `try? await Task.sleep(...)` to sleep a round as usual,
    /// and the loop itself does not exit: this is exactly the control flow Task 1's I3 changed, and it does not make the loop
    /// end early), and it no longer checks an old port the user is not looking at at all.
    /// The "port unknown (manual input)" half is covered by `port == nil`, and here "port
    /// changed but not nil" is additionally covered: the two criteria differ, but the handling converges, both "clear the old
    /// conclusion so it does not mislead the user".
    ///
    /// **`port == nil` must also cancel the look in flight (review H3)**. This was once recorded as a minor
    /// "`report` resurrects for a few hundred milliseconds", and after polling landed, re-measurement showed neither holds:
    /// ① the hit rate: with polling on there is almost always a look in flight (when the machine is busy and a single probe has a 2-second timeout
    /// the duty cycle can exceed half), not just the small window right after the panel is clicked open; ② "a few hundred milliseconds" describes the trigger
    /// window, not the consequence: when that look finishes it writes the old port's `report` back, polling takes over right away
    /// and keeps refreshing it every `pollInterval`: what the user wanted from Cmd+Shift+P was the manual input box, and what they got back
    /// is the previous port's process list + a whole set of "Kill process" buttons + a brand-new timestamp, and it
    /// **does not go away**. Both `report =` sites in `look()` are preceded by `guard !Task.isCancelled`,
    /// so cancel is enough to block this write-back (the half where the probe does not honor cancellation is in the `scheduleLook` docs).
    ///
    /// **When the panel is already open, one more `onPanelOpenChanged(true)` must be sent (review H1)**: the reason
    /// and why it does not make a dead loop are in the property docs of `onPanelOpenChanged`. This line **stays
    /// after `scheduleLook`**: the resend makes the window layer's `show()` synchronously call
    /// `setPollingEnabled(true)`, and the `report?.port` the first polling round reads could still be the value from before
    /// this call. **But this timing interleaving does not actually produce a wrong port today**: the sentence above, "clear `report` when the port
    /// changes", already blocks it first (on a port change the first round reads `nil` and skips, and on the
    /// same port what it reads is the port to be checked this time). Measured: moving this line before `scheduleLook`,
    /// all related tests are still green. So leaving it after is a **second line of defense, not a constraint pinned by tests**:
    /// it keeps "this foreground look" always the last one registered on
    /// `lookTask` before polling gets a chance to start.
    public func openPanel(port: Int?) {
        let wasAlreadyOpen = isPanelOpen
        if report?.port != port { report = nil; lastProbeFailure = nil }
        selectedPort = port
        setPanelOpen(true)
        banner = nil
        if let port {
            scheduleLook(port: port, isBackgroundRefresh: false)
        } else {
            lookTask?.cancel()
        }
        if wasAlreadyOpen { onPanelOpenChanged?(true) }
    }

    /// The only public entry for manual recheck (the "Check" button of `PortInspectorView` goes through here).
    ///
    /// **A real gap found by measurement in review C1**: `look(port:isBackgroundRefresh:)`
    /// itself used to be `public`, callable by anyone directly, and the queueing discipline guaranteed by `scheduleLook`, "at most
    /// one look in flight at a time", was a dead letter: the manual "Check" button of `PortInspectorView` was then
    /// `Task { await model.look(port: p) }`, bypassing the
    /// queue entirely. The reviewer wrote a probe to measure: clicking manual check 5 times in a row drove `maxObservedConcurrency`
    /// to 5; clicking while polling is on also reached 5, colliding on `/usr/sbin/lsof`/
    /// `/bin/ps`, the same shape as the half-gap in `openPanel`, only a different entry.
    /// Now `look` is demoted to `internal` (`PortInspectorView` inside the module and
    /// `@testable` tests can still call it directly, the latter needing to pin `look`'s own behavior without queueing,
    /// such as the `isLooking`/`lastUpdated` cases), and from outside there is only this
    /// method, whose sole job is forwarding to `scheduleLook`.
    ///
    /// **This guarantee is compiler-level only at the module boundary (review N2 correction)**: callers across
    /// `import IMuxUI` (such as other modules in the future) really have no second path, and
    /// `look` is invisible to them. But **inside the module**, `PortInspectorView` itself and
    /// methods newly added to this type in the future: `look` is still `internal`, not `private`, and
    /// can still be called, and the queueing discipline inside the module remains a convention that "everyone remembers to go through
    /// `requestLook`/`scheduleLook`", not something the compiler blocks for you.
    /// The previous version said "becomes a compiler guarantee" here without stating this boundary, which was a half-truth.
    public func requestLook(port: Int) {
        scheduleLook(port: port, isBackgroundRefresh: false)
    }

    /// Refresh button: first the list, then the expanded port. Both go through the same serial queue.
    public func refreshAll() {
        scheduleListing(isBackgroundRefresh: false)
        if let port = selectedPort { scheduleLook(port: port, isBackgroundRefresh: false) }
    }

    /// Full list refresh, queued on the `lookTask` chain: serial with single-port look, at most one set of probes in flight at a time
    /// (reason in `scheduleLook`). It does **not cancel** the look in flight: a list refresh only queues.
    @discardableResult
    private func scheduleListing(isBackgroundRefresh: Bool) -> Task<Void, Never> {
        let previous = lookTask
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.listing.refresh(inspector: self.inspector, panes: self.panes(),
                                       sessionNames: self.sessionNames(),
                                       isBackgroundRefresh: isBackgroundRefresh)
        }
        lookTask = task
        return task
    }

    /// Close the panel. **Idempotent**: see the comment on `onPanelOpenChanged`.
    public func closePanel() {
        setPollingEnabled(false)
        setPanelOpen(false)
    }

    private func setPanelOpen(_ open: Bool) {
        guard isPanelOpen != open else { return }
        isPanelOpen = open
        onPanelOpenChanged?(open)
    }

    /// Called by the window layer based on visibility. When turned on and there is already a `report` (the panel is looking at a specific
    /// port), **check once immediately** before entering the loop: at the moment the user switches the window from covered back to visible,
    /// the last thing they should see is a stale conclusion.
    ///
    /// **It does not go out permanently when `report == nil` (review I3)**: when polling is turned on in the manual input state
    /// (`openPanel(port: nil)`), `report` starts as `nil`, and then
    /// this round's look is skipped and it just sleeps a round and looks again, rather than making the whole loop `return` and exit
    /// early. The original code did a plain `return` here: the user first opens the panel via the Cmd+Shift+P manual
    /// input box (a real path: Task 3's window layer calls
    /// `setPollingEnabled(true)` when the window is visible, which collides exactly), the loop dies on the spot; later the user types a port
    /// by hand and gets a result, `report` goes from `nil` to a value, but the loop has long since exited,
    /// the UI never refreshes automatically again, and there is no hint at all: this was a defect of the original plan itself (not an
    /// execution deviation): "no port to check" should be understood as "skip this round", not "no need to check
    /// from now on either".
    ///
    /// **Concurrency is still 1**: the loop body `await`s one `scheduleLook(...).value`
    /// before sleeping the next round, and shares the same
    /// `scheduleLook` queueing path with manual look (`openPanel`/`requestLook`): this is load-bearing, and is guaranteed by genuinely waiting (`await
    /// previous?.value`), not by `Task.isCancelled` (details in the
    /// `scheduleLook` docs). The previous phase recorded that when the number of concurrent probes ≥
    /// the CPU core count, `ProcessRunner`'s cooperative thread pool starves, which makes timeouts and deadlock protection fail **together** without self-healing;
    /// polling raises the call frequency from "once per user click" to "every 4 seconds while visible", but as long as two
    /// looks never overlap, that account is never touched.
    public func setPollingEnabled(_ enabled: Bool) {
        pollTask?.cancel()
        pollTask = nil
        guard enabled else { return }
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // The port view's list is refreshed every round (spec 2026-10-16-imux-port-view-design §3.5), then the expanded port.
                await self.scheduleListing(isBackgroundRefresh: true).value
                guard !Task.isCancelled else { return }
                // `report?.port` is `nil`: the manual input state, with no port to check:
                // skip this round's look but do not exit the loop: sleep a round and look again, leaving a path of
                // automatic recovery for when the user later gets a result by manual lookup, see the docs above.
                if let port = self.report?.port {
                    await self.scheduleLook(port: port, isBackgroundRefresh: true).value
                    guard !Task.isCancelled else { return }
                }
                try? await Task.sleep(for: self.pollInterval)
            }
        }
    }

    /// Start a look, and guarantee it runs **truly serially** after "the previous look that has not finished", whether that was manually triggered
    /// (`openPanel` reopening the panel with a changed port) or triggered by polling: two sets
    /// of probes are not allowed in flight at the same time.
    ///
    /// **Why `cancel()` alone is not enough**: this is a real gap found by measurement during review:
    /// in the original design `openPanel` used `lookTask` and polling used a separate `pollTask`, and the two
    /// did not know each other. When the user, with polling still in flight (say checking port A), clicked
    /// "View" on the hint bar to switch to a new port B, `openPanel` would start another `look(B)`, completely concurrent with the
    /// `look(A)` in polling that had not finished: measured directly (with a fake runner recording "how
    /// many run() calls have not yet returned at the same time"), `maxObservedConcurrency` did
    /// reach 2, not a theoretical corner case. `cancel()` is cooperative: `look()` internally only checks
    /// `guard !Task.isCancelled` at two places, with several real
    /// `await inspector.xxx()` calls sandwiched between (corresponding to `runner.run()` in the real scenario): after the cancel
    /// signal is sent, a probe already running does not stop early, and `cancel()` can only prevent
    /// a stale result from overwriting a new one, not the concurrent probes themselves.
    ///
    /// Here it instead honestly `await`s the previous one's `.value`: whether or not the previous one was
    /// cancelled or finished, the next probe is guaranteed to start only after it has fully exited. The write order
    /// is thus naturally correct (what starts later necessarily writes `report` later), and `cancel()` alone is no longer needed
    /// to prevent "a stale result overwriting a new one"; but it is still called so that the previous one reaches its
    /// internal criterion and exits early, doing less pointless work, only safety no longer depends on this step taking effect.
    ///
    /// **A foreground request lights the spinner early (review I4)**: `isLooking` used to be set to `true` only inside
    /// the body of `look()`; but if the previous look had not finished, this
    /// request first has to queue at the `await previous?.value` step, and `look()` itself
    /// had not yet started. What happened to the window during that wait: no spinner, the old port's
    /// stale conclusion kept showing, until its turn came and it began probing, and then it suddenly lit up.
    /// A single probe's `probeTimeout` is 2 seconds, and one look has at most three or four probes, so in the worst
    /// case this stretch of "looks like nothing happened" silence lasts several seconds. Here `isLooking` is set to `true` **before
    /// waiting for the previous one** (foreground requests only; background refresh never lights the
    /// spinner, see the parameter docs of `look()`), so the set inside `look()` becomes
    /// an idempotent repeated assignment, and the real reset is still done by `look()`'s `defer`.
    @discardableResult
    private func scheduleLook(port: Int, isBackgroundRefresh: Bool) -> Task<Void, Never> {
        lookTask?.cancel()
        let previous = lookTask
        if !isBackgroundRefresh { isLooking = true }
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.look(port: port, isBackgroundRefresh: isBackgroundRefresh)
        }
        lookTask = task
        return task
    }

    /// - Parameter isBackgroundRefresh: a refresh initiated by polling. When true it **does not touch
    ///   `isLooking`**: otherwise the spinner would flash every polling interval, which is worse than not refreshing.
    ///
    /// **No longer `public`** (review C1): the only external entry is `requestLook(port:)`,
    /// which queues through `scheduleLook`; it stays `internal` here only so that
    /// `scheduleLook` itself inside the module can call it, and `@testable` tests can bypass the queue to pin
    /// this function's own behavior (the `isLooking`/`lastUpdated` tests).
    func look(port: Int, isBackgroundRefresh: Bool = false) async {
        if !isBackgroundRefresh { isLooking = true }
        defer { if !isBackgroundRefresh { isLooking = false } }
        // A foreground recheck (`openPanel` with a changed port, or clicking "Check" to recheck manually) is a genuine
        // "new round of querying", and the force-kill recheck hanging from the previous round is no longer the same
        // matter as this new report: displace it, leaving no button / text pointing at an old pid.
        //
        // **A background refresh does not belong to this kind of "new round" (review I1)**: this used to clear regardless of
        // foreground/background, yet polling calls a background look every `pollInterval` (4 seconds in production).
        // With production parameters `forceKillRecheckDelay=3s`, `pollInterval=
        // 4s`: at t≈3s after SIGTERM is sent the force-kill (SIGKILL) button has just appeared,
        // and the next background poll at t≈4s wipes it: SIGTERM → SIGKILL is the trunk operation of this
        // feature, effectively interrupted by its own polling, a real regression introduced by the new polling feature, not
        // pre-existing behavior. A background refresh checks the **same port**, so
        // the reason "no longer the same matter as this new report" does not hold here. The precise
        // clearing criterion moved after the two `report =` sites below: it clears only when the new result no longer contains
        // the pid `forceKillRecheck` points at (see
        // `clearForceKillRecheckIfPidGone`): only then does "this entry really need to disappear",
        // rather than "polled once by coincidence".
        if !isBackgroundRefresh {
            forceKillRecheckTask?.cancel()
            forceKillRecheck = nil
        }

        let outcome = await inspector.inspect(port: port)
        guard case .listeners(let listeners) = outcome else {
            // `openPanel` only `cancel()`ed the old lookTask, and the probe itself does not honor Task cancellation:
            // the old one still runs to completion. Without this guard it would overwrite the report the new one
            // has already written with a stale result.
            guard !Task.isCancelled else { return }
            // **A background refresh must not overwrite an "already checked" conclusion with "don't know" (review H2)**:
            // this early-exit branch hard-codes `entries` to an empty array, while the whole of `PortInspectorView
            // .actions` is reachable only under `.listeners`: one failed background probe thus wipes the entire list together with the
            // "Still running · Force kill (SIGKILL)" button. The model side has already kept `forceKillRecheck` in these two outcomes for I1/N1,
            // yet the `entries` carrying that button got cleared by the same refresh; with production parameters (polling 4s, probe 2s
            // timeout, recheck delay 3s) this falls exactly into the few seconds when the user is waiting for the button. For the criterion, and for why the foreground
            // still replaces faithfully as before, see `unknownOutcomeReason`.
            if isBackgroundRefresh, let reason = Self.unknownOutcomeReason(outcome) {
                lastProbeFailure = reason
                return
            }
            lastProbeFailure = nil
            report = Report(port: port, outcome: outcome, entries: [])
            lastUpdated = Date()
            clearForceKillRecheckIfPidGone(outcome: outcome, entries: [],
                                           isBackgroundRefresh: isBackgroundRefresh)
            return
        }

        // `nil` = the probe did not succeed; an empty dictionary = it ran but parsed not a single entry (a real
        // `ps -axo` lists at least a bunch of system processes, so parsing none can only mean an unrecognized format).
        // Neither can support **any** attribution conclusion: unify them as "no usable process tree",
        // keeping the same criterion as the two guards in `checkIdentity`.
        let probedTree = await inspector.processTree()
        let tree = (probedTree?.isEmpty == false) ? probedTree : nil
        let names = sessionNames()
        let paneIndex = panes()
        var entries: [Entry] = []
        for listener in listeners {
            let chain = tree.map { ProcessTree.chain(from: listener.pid, in: $0) } ?? []
            // Without a process tree there is no parent chain, and `attribute(chain: [])` would land on `.unattributed`
            // and be shown by the UI as "not under any pane (may be daemonized)": filling an unknown gap with a definite
            // conclusion. This path must itself say "attribution unknown".
            var attribution: PortAttribution = tree == nil
                ? .attributionUnavailable
                : PortAttributor.attribute(chain: chain, panePIDs: paneIndex, sessionNames: names)
            // Killing Docker's forwarding process is wrong: that is not your service, it is Docker itself.
            let isDockerProxy = DockerOutput.isDockerProxy(listener.commandName)
            if isDockerProxy {
                switch await inspector.docker(port: port) {
                case .container(let c): attribution = .docker(c)
                case .dockerButUnreachable(let why): attribution = .dockerUnreachable(why)
                case .notDocker: break
                }
            }
            entries.append(Entry(listener: listener,
                                 commandLine: tree?[listener.pid]?.command,
                                 startedAt: await inspector.startedAt(pid: listener.pid),
                                 chain: chain, attribution: attribution,
                                 isDockerProxy: isDockerProxy,
                                 cwd: await inspector.cwd(pid: listener.pid)))
        }
        guard !Task.isCancelled else { return }
        lastProbeFailure = nil
        report = Report(port: port, outcome: outcome, entries: entries)
        lastUpdated = Date()
        clearForceKillRecheckIfPidGone(outcome: outcome, entries: entries,
                                       isBackgroundRefresh: isBackgroundRefresh)
    }

    /// Whether a background refresh getting this outcome counts as "did not succeed": if so return a sentence that can be told to the user
    /// as the reason (`report` and `lastUpdated` are then both left alone); if not return `nil` (overwrite
    /// as usual). **Background refresh only**: a foreground one is a query the user actively pressed, and any outcome
    /// should be shown faithfully. The criterion is **the same** "knowledge / don't know" split as `clearForceKillRecheckIfPidGone`,
    /// and the two places must not split differently:
    /// - `.listeners`: a complete list, knowledge → overwrite.
    /// - `.free`: explicitly nobody listening, knowledge → overwrite. This one **must** overwrite, and must not be blocked along with
    ///   "non-`.listeners`", for three reasons: ① after killing the holder in another terminal
    ///   the window must turn by itself into "nobody is listening now" (manual acceptance W5 is exactly this); ② if blocked,
    ///   the UI would keep showing a process list pointing at a dead pid with the whole set of kill buttons, more dangerous than the defect
    ///   H2 is meant to fix; ③ the hardest one: blocking it would hang up the orange `lastProbeFailure`
    ///   sentence, while `.free` is a **successful** probe, and saying "asked, explicitly nobody" as
    ///   "the most recent check did not succeed" makes **that explanatory text itself false**.
    /// - `.invisible`: netstat sees the port is still held but lsof cannot give details, and the UI would render that
    ///   as a very definite "held by PID N, but it belongs to another user, needs sudo"; if the previous
    ///   conclusion was your own process, that is a definite false statement → do not overwrite.
    /// - `.probeUnavailable`: the probe itself did not run, nothing is known → do not overwrite.
    private static func unknownOutcomeReason(_ outcome: ProbeOutcome) -> String? {
        switch outcome {
        case .listeners, .free:
            return nil
        case .invisible:
            return L10n.tr("lsof gave no details, but netstat still sees this port in use", comment: "Port inspector")
        case .probeUnavailable(let reason):
            return reason
        }
    }

    /// The precise clearing criterion dedicated to background refresh (review I1, with review N1 correcting the criterion itself): clear
    /// `forceKillRecheck` only in outcomes where the new result **can explicitly say** that pid is gone:
    /// "not found in the array" does not equal "gone".
    ///
    /// **The error N1 corrected**: the early-exit branch (the non-`.listeners` half of `look()`)
    /// used to unconditionally pass in an empty array `[]`, and that half covers more than "the port really has nobody
    /// listening": `.probeUnavailable` (lsof timed out, **the probe did not succeed at all**) and
    /// `.invisible` (netstat **explicitly sees** the port is still held, only lsof cannot see the details because of permissions,
    /// and `pids` sits right in `ProbeOutcome.invisible`) both take the same
    /// branch, and the empty array passed in naturally "finds" no pid, so it was judged "this process
    /// is really gone": a degraded replay of the I1 account: I1 blocked "background polling interrupting
    /// SIGTERM→SIGKILL", and here it is "background polling interrupting it when the probe times out / cannot see clearly",
    /// reachability was not eliminated, only narrowed from "every background refresh" to "the background
    /// refresh where the probe did not succeed": and `probeTimeout` is 2 seconds with polling every 4 seconds, and when the machine is busy enough for lsof
    /// to time out, it is often exactly when the user is waiting for the SIGKILL button to appear.
    ///
    /// **The criterion splits by outcome type** (which are "knowledge", which are "don't know"):
    /// - `.listeners`: a complete list, and this pid is **really not in it**: clear.
    /// - `.free`: explicitly nobody listening, not a single pid: clear.
    /// - `.invisible`: netstat explicitly sees the port is still held, only lsof cannot see
    ///   the details because of permissions: this is not "gone", it is "cannot see clearly": **do not clear**.
    /// - `.probeUnavailable`: the probe itself did not succeed (timed out / did not start up), nothing
    ///   is known at all: **do not clear**.
    ///
    /// **After review H2 the latter two branches can no longer be reached on this background-refresh path**: when `look()` meets
    /// `.invisible`/`.probeUnavailable` it returns first and does not write `report` at all. Keeping
    /// them is not an oversight: it is a fallback in case the criterion in `unknownOutcomeReason` is ever narrowed;
    /// "unreachable" does not mean "can be deleted", and deleting would quietly flip them to "clear". **But this fallback now
    /// has zero coverage** (re-review N3 measured: flipping these two branches to `pidConfirmedGone = true`, with the semantics
    /// fully reversed, left all 40 tests green): what it is meant to guard is exactly the moment when "someone narrows `unknownOutcomeReason`",
    /// and by then it may long since have been silently flipped and be green all the way.
    /// **Whoever narrows `unknownOutcomeReason` must add tests for these two branches at the same time.**
    ///
    /// Keeping (not clearing) carries no risk of killing the wrong thing: before really sending a signal `terminate(force: true)`
    /// itself walks `checkIdentity` again, and that gate is fail-closed, independent of
    /// whether the entry was cleared early here.
    ///
    /// It does not matter that a foreground recheck does not pass through here: it already unconditionally cleared once at the start of `look()`,
    /// and the `guard isBackgroundRefresh` here short-circuits for foreground calls.
    private func clearForceKillRecheckIfPidGone(outcome: ProbeOutcome, entries: [Entry],
                                                isBackgroundRefresh: Bool) {
        guard isBackgroundRefresh, let recheck = forceKillRecheck else { return }
        let pidConfirmedGone: Bool
        switch outcome {
        case .listeners:
            pidConfirmedGone = !entries.contains(where: { $0.listener.pid == recheck.pid })
        case .free:
            pidConfirmedGone = true
        case .invisible, .probeUnavailable:
            pidConfirmedGone = false
        }
        guard pidConfirmedGone else { return }
        forceKillRecheckTask?.cancel()
        forceKillRecheck = nil
    }

    /// Walk the complete recheck again, returning three states: `.matches` (the same process, still running),
    /// `.doesNotMatch` (confirmed it is not: it exited, or the pid has been reused as another process),
    /// `.unknown` (the probe itself did not succeed, don't know). `terminate` (before really sending a signal) and the automatic
    /// recheck (deciding whether to offer the force-kill entry) share the same logic: neither may look only at
    /// "the pid can still be found", and identity must be compared again, for the same reason as the explanation in `terminate` below:
    /// pids get reused.
    private enum RecheckIdentity: Equatable {
        case matches
        case doesNotMatch
        case unknown
    }

    private func checkIdentity(_ entry: Entry) async -> RecheckIdentity {
        // Two guards, with different criteria, both meaning "no usable process tree":
        // ① `nil` = the probe itself did not succeed (timed out / did not start up), which is a **definite** signal given directly by `PortInspector`,
        //    not an inference.
        // ② an empty dictionary = the probe ran but parsed not a single entry. A real `ps -axo` lists at least a bunch of
        //    system processes, so this looks more like "output format not recognized", and likewise is not "this machine
        //    really has not one process".
        guard let tree = await inspector.processTree(), !tree.isEmpty else { return .unknown }
        let current = tree[entry.listener.pid]
        let currentStartedAt = await inspector.startedAt(pid: entry.listener.pid)
        // The pid can be found in the process tree (the `ps -axo` probe itself is fine), yet the `ps -o lstart=` that asks specifically for its start
        // time came back empty-handed: **there are two plausible explanations here**,
        // not one: (a) this `lstart` probe timed out; (b) the process happened to exit between the two independent probes
        // `processTree()` and `startedAt()` (a window of tens of milliseconds),
        // `ps -o lstart= -p <exited pid>` prints nothing, and going through
        // `s.isEmpty ? nil : s` equally returns `nil`: the signals in these two cases are
        // identical here and cannot be told apart, so `.unknown` covers both, not just "probe timed out"
        // (the wording of `PortInspectorView` is narrowed accordingly to "did not succeed", and does not say
        // "probe timed out"). After SIGTERM we wait a few seconds and then see whether it died, and a process shutting down
        // dying within this window is exactly the target scenario of this feature's escalation path, not a theoretical corner.
        //
        // The condition `entry.startedAt != nil` itself also needs explaining: it blocks the path where "`lstart` was never obtained
        // at the initial collection": in that case `currentStartedAt
        // == nil` does not get here to be judged `.unknown`, it falls down into `KillGuard.stillMatches`'s
        // command-name fallback branch (comparing only pid/user/command when neither side has a start time),
        // which may judge `.matches`. That is not a gap this change set out to fix: `KillGuard`'s
        // fallback branch is existing behavior stated in Task 2, and `force: true` goes through the same
        // `checkIdentity`, the criterion is consistent end to end, and no looser exception was opened for force-kill:
        // it is just that "why this condition looks like this" needs one place where it is written down, so nobody
        // takes its absence for an oversight.
        if current != nil, entry.startedAt != nil, currentStartedAt == nil {
            return .unknown
        }
        let matches = KillGuard.stillMatches(entry.listener, current: current,
                                             capturedStartedAt: entry.startedAt,
                                             currentStartedAt: currentStartedAt)
        return matches ? .matches : .doesNotMatch
    }

    /// - Returns: a one-sentence result for the user.
    public func terminate(_ entry: Entry, force: Bool) async -> String {
        guard entry.canTerminate else { return L10n.tr("This process belongs to \(entry.listener.user); it needs sudo", comment: "Port inspector") }
        // pids get reused: between you seeing the panel and pressing the button, that pid may already
        // belong to another process. This recheck is not defensive redundancy: it blocks "killing the wrong process".
        // `force: true` (force kill) goes through **the same** recheck and must not bypass it: the few seconds
        // after SIGTERM are exactly the window in which a pid is most likely to be reused: the process just died, and the pid is immediately
        // recycled to someone else, and sending SIGKILL straight to that pid at that moment is
        // the whole reason this guard exists.
        //
        // **The start time must be fetched again** (the ruling of the Task 2 review): comparing only command names cannot block this feature's
        // most central scenario: restart the dev server → pid reuse → same user, command line still contains `node`
        // → let through → what gets killed is the one just started. `lstart` is the strongest signal for telling "whether the same pid is the same
        // process" (1-second granularity, see `KillGuard`), and it is an independent
        // `ps -o lstart= -p` anyway, so fetching it again costs almost nothing.
        //
        // Note that `startedAt(pid:)` also returns `nil` on timeout, and `KillGuard` is **fail-closed** for
        // "collected before, cannot be collected now": do not add any
        // "skip the recheck if it cannot be fetched" fallback here, which is exactly what it is meant to block.
        //
        // **Folding the decision is right; folding the receipt is not.** `.unknown` and `.doesNotMatch`
        // give the same answer to "may we send the signal" (neither sends: "don't know" must not be translated into
        // "may kill"), so `!= .matches` is used below as the refusal criterion. But the receipt answers
        // **another question**: "what just happened", and the two states give completely different answers to that question,
        // so they must not be folded along: telling `.unknown` "it is no longer the original process" is filling an unknown gap
        // with a definite falsehood, and the user would go by that sentence and decide "then I need not care about that pid".
        // So the three states themselves are used here, not a boolean.
        let identity = await checkIdentity(entry)
        guard identity == .matches else {
            // This refusal path **deliberately does not touch** `forceKillRecheckTask`/`forceKillRecheck`.
            //
            // That task **may really still be asleep** at this moment: this timing does exist: the recheck scheduled after the first
            // `terminate(force: false)` succeeded has not yet woken, the user has clicked "Kill process" once
            // more, and this time it is refused (say the process happened to exit in this window,
            // or the pid was reused); the `return` here does not `cancel()` that still-sleeping old task:
            // it wakes as usual, walks `checkIdentity` again, and writes its own conclusion
            // of that moment into `forceKillRecheck`.
            //
            // Not cancelling it is still safe, but the reason is not "this timing does not exist": that
            // late write is itself an **independent, correct** recheck result: it reflects the real state at the moment
            // it executed, not the replay of some stale data. `forceKillRecheck`
            // never takes part in the decision "may the signal be sent" (that is always decided by `terminate` calling
            // `checkIdentity` again itself, see the big comment above); it is only responsible for "whether to show the user
            // the force-kill entry", and writing a bit later, or being overwritten by a later genuinely successful
            // `terminate(force: false)`, can never cause any unsafe signal
            // to be sent.
            if identity == .unknown {
                return L10n.tr("Couldn't confirm PID \(String(entry.listener.pid)) is still the same process (the probe failed), so no signal was sent", comment: "Port inspector")
            }
            return L10n.tr("PID \(String(entry.listener.pid)) is no longer the same process, so no signal was sent", comment: "Port inspector")
        }
        let signal: Int32 = force ? SIGKILL : SIGTERM
        guard terminator.terminate(pid: entry.listener.pid, signal: signal) else {
            return L10n.tr("Sending the signal failed (the process may have exited)", comment: "Port inspector")
        }
        if force {
            // The force-kill path is finished: whether or not it succeeded, no entry is offered any more: failing once more
            // should not make the user click the same button repeatedly.
            forceKillRecheckTask?.cancel()
            forceKillRecheck = nil
        } else {
            scheduleForceKillRecheck(entry)
        }
        return force ? L10n.tr("Sent SIGKILL", comment: "Port inspector") : L10n.tr("Sent SIGTERM", comment: "Port inspector")
    }

    /// Schedule a recheck after SIGTERM is sent.
    ///
    /// **First clear `forceKillRecheck` at the start**: this is the fourth of those four clearing points (see the property docs of `forceKillRecheck`
    /// for the full list): it covers the path "the user clicks 'Kill process' once more"
    /// (the button given by the previous recheck may still be on the UI). Without this line, the UI
    /// would, in the few seconds before the new recheck finishes, state
    /// a conclusion it no longer knows whether it still holds.
    ///
    /// **No cancel-on-dismiss here**: the panel is now a persistent independent window (Task 3's
    /// scope; the sentence "the panel is a sheet" that this comment used to carry was outdated and is corrected in this change),
    /// and the user may call `closePanel()` to close the window before the recheck finishes; but this
    /// task only reads and never writes dangerous state (it sends no signal at all), so not cancelling it when the panel closes is safe:
    /// at worst `forceKillRecheck` is set to a value nobody is looking at right now, and its
    /// clearing points (the start of a foreground recheck in `look()`, the pid-precise clear at the end of `look()`,
    /// the start of this method) cover all the paths by which "the user will see the panel again".
    /// **The one exception, and the pillar this safety really rests on right now**:
    /// `openPanel(port: nil)` (Cmd+Shift+P manual reopen) does not clear this field, and is
    /// still safe purely because that path sets `report` to `nil`:
    /// `PortInspectorView.actions` cannot reach any line that reads `forceKillRecheck`.
    /// For the detailed account see the docs of the `forceKillRecheck` property itself. Cancelling this Task would instead need
    /// a "panel closed" signal wired in, an extra layer of complexity that buys no correctness gain, so
    /// we chose to let it run to completion.
    private func scheduleForceKillRecheck(_ entry: Entry) {
        forceKillRecheckTask?.cancel()
        forceKillRecheck = nil
        forceKillRecheckTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.forceKillRecheckDelay)
            // It blocks "an old recheck displaced by a new round", not "the panel closed": see the comment above.
            guard !Task.isCancelled else { return }
            let identity = await self.checkIdentity(entry)
            guard !Task.isCancelled else { return }
            let outcome: ForceKillRecheck.Outcome
            switch identity {
            case .matches: outcome = .stillRunning
            case .doesNotMatch: outcome = .exited
            case .unknown: outcome = .unknown
            }
            self.forceKillRecheck = ForceKillRecheck(pid: entry.listener.pid, outcome: outcome)
        }
    }
}
