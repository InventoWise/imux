import Foundation
import Observation
import PortForensics
import TmuxCore
import TmuxRender

/// The coordinator that joins the protocol layer to the UI layer.
///
/// Two hard constraints shape it:
/// 1. §15.4 atomicity: switching the visible pane must be **close stream → rebuild → open stream**,
///    otherwise feeding increments while capturing leaves the starting point off, and the whole screen is misaligned by a row (measured in Phase 0).
/// 2. §13 isolation: every visible pane has its own renderer state, and terminal state is never shared.
///    Phase 1 reused one PaneController + TerminalView across sessions, and the price has been paid:
///    kitty keyboard protocol state leaked, and Ctrl+C by the user produced the residue `9;5u`. Tabs turn "switching the visible pane"
///    from occasional into the core interaction, so it was changed to: one "view a window" = one episode =
///    a brand-new PaneController + render target, destroyed on switching away.
@MainActor
@Observable
public final class IMuxSession {
    public let model = AppModel()

    /// Port forensics. All state lives on it; here it is only given a host.
    public let ports: PortForensicsModel

    /// The runbook view occupies the main area (spec 2026-10-22-imux-runbook-main-view-design). Mutually exclusive with the port view;
    /// writes go through the `IMuxSession+MainArea` methods; runtime state, not persisted.
    public internal(set) var isRunbookOpen = false

    /// Called when a pane has finished restoring its screen with capture-pane and starts receiving output (switching window, startup).
    /// The restored screen has no OSC 133 marks, so shell integration uses this to ask idle shells to redraw the prompt (`ShellHookReloader`).
    @ObservationIgnored var onPaneRestored: ((String) -> Void)?
    /// Called after a snapshot lands in the model (structural events, fallback refresh). The auto backup updates from it (`CommandBookCoordinator`).
    @ObservationIgnored var onSnapshotApplied: (() -> Void)?
    /// Called before the server may go away (upgrading tmux, confirming a server restart): write the auto backup to disk.
    @ObservationIgnored var saveBackupNow: (() -> Void)?
    /// The user confirmed a server restart in iMux (the "Version mismatch" page): the automatic restore afterward includes the commands (spec 2026-10-18 §5.0 C).
    /// iMux records it itself before sending `kill-server`, and the automatic restore clears it after reading.
    @ObservationIgnored var serverRestartRequested = false
    /// Whether this pane is a shell idle at the prompt (used to reuse a same-named window at launch, see `idleWindow`). nil = do not reuse.
    @ObservationIgnored var isIdleShell: ((TmuxPaneInfo) -> Bool)?
    /// This connection's server (`#{pid}:#{start_time}`, see `BootstrapProbe`). nil = never connected.
    @ObservationIgnored public internal(set) var serverIdentity: String?

    /// One group of panes per window. key = windowID.
    ///
    /// **The publish point moved here.** Previously `paneGroup` was a stored property, and a generation change triggered
    /// view redraw by assigning it a new instance; now it is computed, so **this dictionary must be observed**: marking it
    /// `@ObservationIgnored` would stop generation changes from triggering redraw, and the symptom is the screen not moving after switching tabs.
    ///
    /// Only the episode's group is on screen (`beginEpisode` replaces the rest wholesale each time).
    var paneGroups: [String: PaneGroupController] = [:]

    /// The moment each window was last changed by a `%layout-change` event (zoom state / geometry),
    /// on the same monotonic clock as `TmuxSnapshot.sequence` (uptime nanoseconds).
    ///
    /// "Geometry goes by events, snapshots go by sequence": a snapshot's sequence is taken **before** sending the list commands, so a snapshot earlier than it
    /// may not have read the zoom / restore the event already reported. `syncGroup` uses this criterion to keep them from overriding events.
    /// Does not trigger redraw, not observed. **Per-connection state**: `teardownConnection` clears it,
    /// since a new connection's snapshot sequence is not comparable with an old connection's event moments.
    @ObservationIgnored var layoutEventStamp: [String: UInt64] = [:]

    /// Panes whose size changed and which must be re-aligned to tmux once the size settles (`scheduleResync`).
    /// Per-connection state: `teardownConnection` clears it.
    @ObservationIgnored var pendingResync: Set<String> = []
    @ObservationIgnored var resyncTask: Task<Void, Never>?

    /// The group used when there is no episode yet.
    ///
    /// **It must be one long-lived instance, and it must be built by `makePaneGroup()`**; both are load-bearing:
    /// - On cold start the `GeometryReader` container size arrives **first** and the episode later; that size is stored
    ///   on this group, and `beginEpisode` carries it into the first real episode via `sizeFacts`. Building
    ///   a new one each time would lose the container size, which is exactly the "terminal never fills after launch" fixed in e845983.
    /// - It needs the `onClientGrid` outlet, otherwise the cell count computed the moment the cell size arrives cannot be sent.
    ///
    /// Not marked `@ObservationIgnored`: `teardownConnection` assigns it a new instance, and that must publish.
    /// `internal` rather than `private`: `noteCellSize` in `IMuxSession+Episode.swift`
    /// must send the cell size to it too (the group used when there is no episode yet must also be able to convert to cell counts).
    var idleGroup: PaneGroupController

    /// The current episode's group: **one window's set of panes** (since Phase 3; in Phase 2 it was
    /// a single pane). With no episode it gives `idleGroup`, not nil: the callers are at 55 sites,
    /// and making each handle an optional would only leak everywhere.
    public var paneGroup: PaneGroupController {
        visibleEpisodeWindowID.flatMap { paneGroups[$0] } ?? idleGroup
    }

    /// Which tabs have "new output you have not seen". Counted ourselves, not with tmux's flags:
    /// the reason is in `WindowActivity`.
    public let activity = WindowActivity()

    /// The "exited / failed" mark on a sidebar session row (spec 2026-10-16).
    let health = SessionStatusBoard()
    /// The "arrow keys turn into ^[[A" hint (`RawEchoHint`).
    public let rawEcho = RawEchoHints()
    /// The loop that refreshes the snapshot every 3 seconds (tied to the connection lifetime, cancelled with `teardownConnection`).
    @ObservationIgnored private var healthRefreshTask: Task<Void, Never>?

    /// The focused pane's controller.
    ///
    /// In Phase 2 it was "the one and only controller" and a stored property; after splits "the only" is gone,
    /// and it became "the focused one in the group". The name and the contract are kept as they were, because for callers
    /// the contract did not change by a word: **there is always a controller available** (a placeholder instance while the group is still empty),
    /// and the dozens of references in production and tests need exactly that.
    public var paneController: PaneController {
        paneGroup.focusedController ?? placeholderController
    }

    /// The placeholder controller while the group is still empty (no window selected yet / connection torn down).
    /// `teardownConnection` **replaces it**, not just clears it: for the same reason as replacing the `paneGroup`
    /// instance: a retired instance still carries closures that captured the previous connection.
    @ObservationIgnored var placeholderController: PaneController

    /// internal: `TmuxBootstrap` needs it to run a one-shot tmux before the connection.
    @ObservationIgnored let socketName: String
    /// For test injection. Production goes through TmuxDiscovery and does not fake an install record.
    @ObservationIgnored let tmuxPathOverride: String?
    /// The "tmux matching the server" the user chose on the version-mismatch page. In memory only: the next launch finds tmux again,
    /// and if the server is still the old one it asks again, not remembering an old version for the user.
    @ObservationIgnored var chosenTmuxPath: String?
    /// The tmux to use directly without probing: the one the user chose on the version-mismatch page takes priority (the newest explicit intent), then the test-injected one.
    var pinnedTmuxPath: String? { chosenTmuxPath ?? tmuxPathOverride }
    /// The no-reply time limit of a single command, handed as is to each connection's `CommandPipeline` (for the semantics and the
    /// origin of the default see `CommandPipeline.commandTimeout`).
    ///
    /// This injection point is **not there to make production configurable**: production only uses the default. It exists so that
    /// the **end-to-end** chain "timeout → declared dead → disconnect → reconnect entry surfaces in the terminal area" can get into automated
    /// criteria for the first time: a default of 10s means an E2E takes at least 10 seconds (plus the time
    /// to start tmux and attach), and nobody would keep such a test in the frequently run suite,
    /// so on this chain only the small section in the pipe is covered by unit tests, and the wiring itself has zero coverage.
    /// After injecting a sub-second value, it goes through **the same** death-declaring path, with only the time limit differing.
    @ObservationIgnored private let commandTimeout: Duration
    @ObservationIgnored private var resolvedTmuxPath: String?
    /// The tmux found for this connection (shown on the Settings "About" page). Nil when the path was specified via `MUX_TMUX_PATH` / an init parameter with no probing;
    /// when a matching tmux was chosen on the version-mismatch page it is that one (`useTmux`).
    @ObservationIgnored public internal(set) var tmuxInstall: TmuxInstall?
    /// internal rather than private: the `completeEpisode` moved out into `IMuxSession+Episode.swift`
    /// needs it: not to send a command (that is `runDirect`), but to **get the object
    /// itself**: `PaneStateRestorer.restore(using:)` and the liveness check of `guard let client`
    /// can only take the client. An extension in another file cannot see private; visibility is the price of splitting files.
    ///
    /// Warning: **an entry that bypasses the pipe, do not add call sites**. The original bug of §15.4 was two command paths coexisting
    /// (a direct `-A on` overtook the `-A off` in the pipe, the pane's stream closed permanently = all black). Wherever a command is sent
    /// without wanting a return value, always use `enqueue`; where a reply is awaited, use `runDirect`.
    @ObservationIgnored var client: TmuxControlClient?
    /// **One per connection**, not reusable: the dispatcher is one-shot. Its pump ends with
    /// `client.events`, and at the end marks itself `finished`; afterward
    /// `subscribe()` returns a stream that **ends on the spot**, and `broadcast` drops everything.
    /// If an old instance were kept on reconnect, eventTask / reconcilerTask would immediately get an empty stream:
    /// the connection is fine and commands can be sent, but not a single `%output` or structural change is received,
    /// and the UI stays on the screen from the capture rebuild and never moves again.
    @ObservationIgnored private var dispatcher = TmuxEventDispatcher()
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var reconcilerTask: Task<Void, Never>?
    /// The connection epoch. `teardownConnection()` increments it once = "the previous connection ends here".
    ///
    /// What it blocks is not concurrency but **old tasks that wake up too late**: the snapshot fetch and the reconcile loop may both be parked in
    /// a tmux round trip, and `cancel()` does not pull them off the suspension point. If they wake and write shared state
    /// as usual, they write the **new connection's** state: see the guard comments in `refreshSnapshot()` and
    /// `reconcilerTask` for specifics (re-applying a whole set of no-longer-existing sessions back into the model).
    /// **The command pump is not in this category**: the pump side's stale protection is already guaranteed by `CommandPipeline` swapping instances
    /// (`shutdown()` removes the runner), and no epoch guard is needed or present any more.
    /// Not `private`: Tasks started in `TmuxBootstrap.swift` must also carry the epoch guard
    /// (a `guard connectionEpoch == epoch` after each of the two one-shot tmux processes),
    /// and Swift's `private` only reaches the end of this file. (`AppModel.swift` and `CommandPipeline.swift`
    /// only mention it in comments and do not read it.)
    @ObservationIgnored var connectionEpoch = 0
    /// A connection is being established. Blocks a duplicate `reconnect()` (the user double-clicking "Reconnect"):
    /// two concurrent connects would create two PTYs and two clients, the later one overwriting `self.client`,
    /// and the earlier one neither referenced nor cleaned up: an orphan tmux client that never exits.
    @ObservationIgnored private var isConnecting = false

    /// The registered render target: **every** new episode binds it automatically.
    /// This is **only** for the headless path (tests, script-driven); the GUI must never go through here, for the reason see the comments of
    /// `bind(sink:)`.
    /// internal rather than private: `beginEpisode` moved out, see `IMuxSession+Episode.swift`.
    @ObservationIgnored var externalSink: (any TerminalSink)?
    /// Command pipe: the only outlet for all fire-and-forget commands, implemented in `CommandPipeline`.
    /// **A new instance per connection**: a reconnect resets by "replacing the whole thing", not by zeroing fields one by one.
    /// So the discipline "remember to reset the sequence number and the barrier together", which always gets forgotten, becomes
    /// a structural fact that holds naturally when the instance is replaced. nil = no connection (before start / after teardown).
    /// It is not UI state and is not observed.
    @ObservationIgnored private var pipeline: CommandPipeline?
    /// Which **window** the current episode is looking at (in Phase 2 it recorded a pane).
    ///
    /// Changing it to window scale is not an incidental rename. The "reconcile does not self-excite" argument in `reconcileEpisode`
    /// explicitly depends on **geometry not being in the criterion**: every drop of a divider drag sends `resize-pane`,
    /// which brings `%layout-change` and a new snapshot, and once the criterion takes in a pane's rectangle (or something like "who the active
    /// pane is", which changes with the pane set), the argument's premise vanishes on the spot.
    /// Now an episode changes only when the window changes; additions, removals and geometry changes within the same window
    /// go through `syncGroup`'s incremental reconcile and **do not change the episode**.
    /// internal rather than private: `beginEpisode` moved out, see `IMuxSession+Episode.swift`.
    /// **Not `@ObservationIgnored`**: `paneGroup` is computed and reads exactly this field,
    /// and the view's dependency on `paneGroup` is tracked only through it together with `paneGroups`.
    var visibleEpisodeWindowID: String?
    /// Which session the control client is attached to right now.
    /// tmux's control client only pushes `%output` for **the session it is attached to**,
    /// so "which session is being viewed" must carry the client along. Landing elsewhere does not result in all black
    /// but in an "alive but frozen" terminal: the screen from the capture rebuild is there and then never moves again.
    /// internal rather than private: `killSession` in `IMuxSession+Sessions.swift`
    /// must judge "whether the one being killed is the one we are connected to": that is the only basis for deciding whether to move out first.
    /// **Read-only use**; writes remain only in `attach(sessionID:)` in this file.
    @ObservationIgnored var attachedSessionID: String?

    /// The number of selects in flight, and the debt of "reconcile was postponed". See `withSelectionInFlight`.
    @ObservationIgnored private var selectionsInFlight = 0
    @ObservationIgnored private var deferredReconcile = false
    /// The selection epoch. Incremented on each `select(...)`, and used after a suspension point to judge "am I still the latest".
    /// Without it, in a fast A→B switch the late-resuming `select(A)` would re-read the `selectedWindowID`
    /// that has already become B, and tear down and rebuild the just-started B episode (the UI flickers once).
    /// The double guard blocks "an old closure polluting the new episode", but not "an old select displacing the new episode".
    /// internal rather than private: the convergence of reconcile can only be asserted by "did it stop",
    /// and "stopped" = this count no longer grows. Tests need to read it.
    @ObservationIgnored private(set) var selectionGeneration = 0

    /// The production no-reply time limit for commands. **Defined only in `CommandPipeline`**; this just forwards.
    ///
    /// The extra hop is needed because `init` is public while `CommandPipeline` is internal:
    /// the default parameter value of a public function cannot reference an internal type (the compiler rejects it outright).
    /// Forwarding once beats writing a `.seconds(10)` in each of two places: those two numbers would diverge sooner or later, and the day they diverge,
    /// the question "does the E2E actually verify the production configuration" has no answer.
    public static let defaultCommandTimeout: Duration = CommandPipeline.defaultCommandTimeout

    /// - Parameter commandTimeout: see the property of the same name. The default is the production value, and callers do not pass it.
    public init(socketName: String = "default", tmuxPath: String? = nil,
                commandTimeout: Duration = IMuxSession.defaultCommandTimeout) {
        self.socketName = socketName
        self.tmuxPathOverride = tmuxPath
        self.commandTimeout = commandTimeout
        // Placeholder episode: gives the view something to bind to before any window is selected.
        self.placeholderController = PaneController()
        self.idleGroup = PaneGroupController()
        // Before self is fully initialized it cannot be captured by any closure; panes/sessionNames are placeholders for now, replaced with the real ones below.
        self.ports = PortForensicsModel(
            inspector: PortInspector(runner: SystemProcessRunner()),
            terminator: SystemProcessTerminator(), panes: { [:] }, sessionNames: { [:] })
        // Wire the outlets after init: the closure holds self weakly, to avoid a cycle.
        self.placeholderController.sendCommand = { [weak self] command in
            self?.enqueue(command)
        }
        self.idleGroup = makePaneGroup(windowID: nil)
        self.ports.panes = { [weak self] in self?.panePIDIndex() ?? [:] }
        self.ports.sessionNames = { [weak self] in self?.sessionNameIndex() ?? [:] }
        // "Go to this pane" = return to the terminal and then switch over (the port view replaces the terminal area, spec 2026-10-16-imux-port-view-design §3.4).
        self.ports.onJump = { [weak self] in
            self?.showTerminal()
            self?.jump(to: $0)
        }
    }

    /// Register the render target. The semantics are "register", not "one-time handover": every new episode binds it.
    ///
    /// **For the headless path only (tests, script-driven). The GUI must not call this method**:
    /// `IMuxTerminalView.makeNSView` should keep calling `controller.bind(sink:)` directly,
    /// building each episode a sink that belongs to its own view.
    /// Reason: the sink registered here is automatically bound to the **next** episode by `beginEpisode`.
    /// If the GUI went this way, on switching tabs the new controller would immediately get the **previous view's** sink →
    /// `onSinkBound` fires → the new episode finishes its rebuild and adopts against a retired view;
    /// when the new view really binds, the `paneID == nil` guard no longer holds → it just returns,
    /// and the new view never gets its rebuild, leaving the screen all black.
    /// After splits it binds only the **focused pane**: the headless path (tests, scripts) has always looked at
    /// "the screen visible right now", and one sink cannot hold the byte streams of N panes: mixing them
    /// only yields a noise nobody can match up. To look at other panes, `paneGroup.controller(for:)`
    /// binds each separately.
    public func bind(sink: any TerminalSink) {
        externalSink = sink
        paneController.bind(sink: sink)
    }

    /// First connection. Called once at app launch.
    ///
    /// **It does not throw for "cannot connect"**: besides `client.connect()`'s own failure (a programmatic error
    /// the caller may want to know, thrown as is), every other situation that cannot proceed is written into
    /// `model.status`: tmux not installed, version too low, not a single session. The reason is that none of these
    /// is an error but a **state to show the user**, and each has a corresponding way out (install tmux,
    /// `tmux new -s`, click Reconnect); throwing would only let the GUI's `try?` swallow it,
    /// leaving the UI on "Connecting…": exactly the dead end this change was meant to remove.
    public func start() async throws {
        guard !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false }
        try await connect()
    }

    /// Manual reconnect. The only way out after disconnection (the §33 guidance lands in `ContentView`'s terminal area).
    ///
    /// **Deliberately no automatic polling**: in the vast majority of disconnections it is "the last session is gone and
    /// the tmux server exited by itself", and retrying repeatedly against a server that has exited is just noise.
    /// Triggered by the user clicking "Reconnect"; in addition `CommandBookCoordinator` calls it once automatically on "connected → disconnected"
    /// (automatic restore, spec 2026-10-18 §5.0), and on failure it stops on the page and does not try again.
    ///
    /// It never throws: every one of its exits has been written into `model.status`, and the caller (a button)
    /// has no second way to handle it.
    public func reconnect() async {
        guard !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false }
        // Tear the previous connection down cleanly before rebuilding. Both must be done before connect:
        // leftover tasks would fight the new connection for state, and a leftover model would make the new snapshot pile onto wreckage.
        // Idempotent: the `%exit` path has probably already torn down once.
        await teardownConnection()
        model.reset()
        try? await connect()
    }

    private func connect() async throws {
        // The probes below all suspend (they used to run synchronously on the main thread, see `BoundedSubprocess`), and during the suspension
        // the connection may already have been torn down (Quit, `invalidate()`). Check the epoch once before spawning a process and before building the connection.
        let startEpoch = connectionEpoch
        let tmuxPath: String
        if let pinnedTmuxPath {
            tmuxPath = pinnedTmuxPath
        } else {
            let found: TmuxInstall
            do {
                found = try await TmuxDiscovery.findOffMainThread()
            } catch TmuxDiscoveryError.timedOut {
                model.setStatus(.tmuxUnavailable(.detect(.unresponsive)))
                return
            } catch {
                model.setStatus(.tmuxUnavailable(.detect(.notFound)))
                return
            }
            guard connectionEpoch == startEpoch else { return }
            guard found.isSupported else {
                model.setStatus(.tmuxUnavailable(.detect(.tooOld(version: found.version, path: found.path))))
                return
            }
            tmuxPath = found.path
            tmuxInstall = found
        }
        resolvedTmuxPath = tmuxPath
        // The two things the exit cleanup (restoring `detach-on-destroy`) needs are only complete at this moment (tmux path +
        // socket name). Registered here, not in init: at init we do not yet know where tmux is, or even whether there is a tmux.
        let socket = socketName
        DetachOnDestroy.terminationCleanup = {
            DetachOnDestroy.restoreMarked(tmuxPath: tmuxPath, socketName: socket)
        }
        model.setStatus(.connecting)

        // First attach any one session to establish the control client, then switch with switch-client
        // (the connection is not rebuilt for session switches, design doc §23).
        let probe: BootstrapProbe
        do {
            probe = try await firstSessionName(tmuxPath: tmuxPath)
        } catch FirstSessionError.incompatible {
            // This tmux cannot talk to the running server (new server + old client), see `TmuxVersionMismatch`.
            await reportVersionMismatch(tmuxPath: tmuxPath, serverVersion: nil, serverPID: nil, epoch: startEpoch)
            return
        } catch FirstSessionError.unresponsive {
            // The server is there but does not reply (frozen, stuck on something). Not noSessions: running
            // `tmux new` in a terminal does not solve it, and what the user should know is "tmux is stuck".
            model.setStatus(.failed(L10n.tr("tmux isn't responding (the server may be stuck). Click Reconnect in a moment.", comment: "Recovery page detail")))
            return
        } catch {
            // tmux cannot even run (bad path, permissions): this is the real error.
            model.setStatus(.failed(L10n.tr("Listing sessions failed: \(error.localizedDescription)", comment: "Recovery page detail")))
            throw error
        }
        guard connectionEpoch == startEpoch else { return }
        // No session to attach: **not an error, but guidance**. This is the path taken when the user has just closed the last
        // tab (§53 Case 0, Phase 1 does not support in-app creation).
        guard let bootstrap = probe.session else {
            model.setStatus(.noSessions)
            return
        }
        // Select it when the first snapshot lands, rather than the first in the sidebar: otherwise the first is selected, `.task(id:)`
        // switches the client over, and then it is corrected back: two switch-clients, and it also refreshes the first one's
        // last_attached to "recently viewed".
        model.preferredSessionName = bootstrap
        serverIdentity = probe.serverIdentity
        let client = TmuxControlClient(config: .init(
            tmuxPath: tmuxPath, socketName: socketName,
            sessionName: bootstrap, rows: 40, cols: 120))
        do {
            try await client.connect()
        } catch {
            // The failed attempt may already have spawned a PTY and tmux child process (a handshake timeout does exactly that),
            // so clean up ourselves before leaving. "Reconnect" is a button that can be clicked repeatedly, and without cleanup every click
            // would leak an fd and a process.
            await client.disconnect()
            // With an old server + new client, `-CC attach` neither outputs nor exits, and what lands here is a handshake timeout.
            // Report it this way only if the versions really differ; a failure at the same version stays a generic connection failure.
            if let serverVersion = probe.serverVersion,
               await reportVersionMismatch(tmuxPath: tmuxPath, serverVersion: serverVersion,
                                           serverPID: probe.serverPID, epoch: startEpoch) {
                return
            }
            model.setStatus(.failed(L10n.tr("Connecting to tmux failed: \(error.localizedDescription)", comment: "Recovery page detail")))
            throw error
        }
        self.client = client
        // From this moment all tasks belong to this connection. Teardown advances the epoch and voids them.
        let epoch = connectionEpoch

        // **Startup self-heal**: give back windows pinned by an old version (before spec 2026-10-15).
        //
        // The current iMux no longer pins and has no unpin on the exit path either; but the old version's pins are server-side
        // state that outlives the process (measured: after the client disconnected, the pinned size was still there as is), and may
        // still be left on the user's server: attaching from iTerm shows a small window shrunk into a corner.
        //
        // Only give back those carrying the `@imux_pinned` marker: tmux has no format variable that shows "was pinned" (measured
        // `#{window_manual}` is always empty), and unpinning everything would also wash away sizes the user set
        // with `resize-window` themselves.
        //
        // It must be here: `pipeline` is not built yet, so it goes through a bare `client.run`; and precisely because it
        // comes before any pane subscription, it does not conflict with the §15.4 taboo "sending around the pipe directly overtakes `-A on`":
        // at this moment there is not a single subscription yet.
        await WindowPinning.healStalePins(using: client)
        await DetachOnDestroy.suppress(using: client)

        // Command pipe: the only outlet for all fire-and-forget commands, semantics in `CommandPipeline`.
        // **Replacing with a new instance is the reset**: the previous connection's sequence number and barrier are voided with the old instance,
        // and a late-waking old pump can only write its own state that nobody reads any more; this used to need the
        // `connectionEpoch` guard to keep "a stale pump advancing the new connection's completedSeq" out.
        pipeline?.shutdown()
        pipeline = CommandPipeline(commandTimeout: commandTimeout)
        // A command that gets no reply = the connection is dead, not "this command is slow" (reason in `commandTimeout`).
        // Take **exactly the same** disconnect path as `%exit`: cleanup + `.failed` + the reconnect entry in the terminal area.
        // No separate "timeout-only" degradation: the user can do only one thing (reconnect),
        // and one more state is just one more path to maintain.
        //
        // The callback is synchronous while cleanup is async, so start a Task; once there is a Task it must check the epoch,
        // for exactly the same reason as eventTask / reconcilerTask. The two windows each have an owner:
        // - the pipe side (`runner != nil` in `CommandPipeline`) blocks "already shut down before reporting":
        //   that timeout belonged to a connection already torn down;
        // - the epoch here blocks "not yet torn down when reporting, but someone has already reconnected before the cleanup ran".
        //   Without it, a connection that should have died long ago would cut off, on the spot, the new connection the user just brought up.
        // It also makes the later one quietly exit when `%exit` and a timeout race to report, not overwriting the recovery panel's text.
        //
        // Everything after reaching `noteControlClientExit` is idempotent: the pipe has already shut itself down once before the callback fires
        // (that very shutdown "releases the pending drain"), and the second one in teardown is a no-op.
        //
        // Warning: deliberately **do not write the command content into reason**: the pipe carries `TmuxInput.rawCommand`,
        // which is bytes the user typed into the terminal verbatim (passwords included), and reason is shown as is on the recovery panel.
        pipeline?.onStall = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.connectionEpoch == epoch else { return }
                await self.noteControlClientExit(reason: TmuxControlClient.stallExitReason)
            }
        }
        pipeline?.start { [weak self] command in
            _ = try? await self?.client?.run(command)
        }

        // All subscriptions go through the dispatcher: a bare client.events is unicast, and multiple consumers would steal events from each other.
        //
        // **Only after both subscribers are registered, `start(consuming:)`.** The other way round,
        // the Task `start` spawns on the spot would immediately drain `client.events`, and `broadcast`
        // would drop events one by one against a subscriber table not yet complete, and tmux does not resend. The window here
        // is especially wide: below it lie a `StateReconciler` construction and a second `subscribe()`.
        // Measured symptom: the connection that lost events received 9 `%output` lines while the dispatcher saw none,
        // and the screen froze on the rebuilt screen; on the main connection it would be overwritten by the following capture rebuild, but the nature is the same.
        //
        // **Subscribe only to the kinds the switch below really handles** (filtering happens in the dispatcher, without entering
        // the MainActor). Every line of a command reply is also a message, and taking it in just to `default: break` would waste
        // a MainActor hop per line, with `%layout-change` stuck behind: reason and measurements in
        // `TmuxEventDispatcher.subscribe(where:)`. When changing the switch, change this too.
        let (_, outputStream) = await dispatcher.subscribe(where: Self.isRenderEvent)
        eventTask = Task { @MainActor [weak self] in
            for await message in outputStream {
                guard let self, self.connectionEpoch == epoch else { return }
                switch message {
                case .output(let pane, let bytes),
                     .extendedOutput(let pane, _, let bytes):
                    // What is read is "this moment's" episode: a retired controller's paneID is cleared,
                    // so even an old event is dropped by its own guard. The group level adds another block of
                    // "not this group's pane"; the two criteria each guard one side, not redundant.
                    // Dispatch to **all** groups, each filtering by its own pane set.
                    // No separate paneID→windowID index is maintained for this: the number of blocks is single digits,
                    // and asking group by group is single-digit dictionary lookups; once such an index
                    // drifts from `syncGroup`, the symptom is a silent failure like "one block never refreshes".
                    for group in self.paneGroups.values {
                        group.handleOutput(pane: pane, bytes: bytes)
                    }
                    // Put here and not in PaneController: during a rebuild feedOpen == false there would drop increments.
                    self.ports.observe(pane: pane, bytes: bytes)
                    // The only data source for the badge. Placing it **before** the routing would also work, but here fits better:
                    // a group handles only its own window's panes, whereas the activity mark cares precisely about **other** windows.
                    self.activity.noteOutput(pane: pane)
                case .layoutChange(let window, let layout, let visibleLayout, let flags):
                    // Geometry goes by **events**, not snapshots; see `applyLayout` for the reason. Whether it is zoomed comes from the flags.
                    self.applyLayout(window: window, layout: layout,
                                     zoomedPaneID: TmuxLayout.zoomedPane(
                                        flags: flags, visibleLayout: visibleLayout))
                case .exit(let reason):
                    await self.noteControlClientExit(reason: reason)
                default:
                    break
                }
            }
            // The event stream ended but nobody tore this connection down = the connection died by itself and had no chance to
            // leave an `%exit` (the server was SIGKILLed, or the pty broke, both look like this). Without this branch
            // such a death would leave the app on "● tmux connected" and the recovery entry would never appear:
            // a normal detach goes through the `%exit` branch, where the epoch has already been advanced, and here it recognizes
            // itself as stale and skips, not tearing down twice.
            guard let self, self.connectionEpoch == epoch else { return }
            await self.noteControlClientExit(reason: nil)
        }

        // Structural changes (external rename / kill / split) are followed automatically.
        let reconciler = StateReconciler(client: client)
        // The reconciler only recognizes structural events (`StateReconciler.note`), and the notifier below inherits
        // the MainActor: likewise filter in the dispatcher first.
        let (_, structuralStream) = await dispatcher.subscribe(where: \.isStructural)
        // Only now that the subscribers are all registered do we let events in (reason in the paragraph above).
        await dispatcher.start(consuming: client)
        reconcilerTask = Task { @MainActor [weak self] in
            let notifier = Task { for await m in structuralStream { await reconciler.note(m) } }
            defer { notifier.cancel() }
            for await snapshot in reconciler.snapshots {
                // Check the epoch: a stale reconcile loop would apply a whole set of no-longer-existing
                // sessions/windows and refill the model that was just emptied.
                guard let self, self.connectionEpoch == epoch else { return }
                self.applySnapshot(snapshot)
                await self.reconcileEpisode()
            }
        }
        // Foreground command / `@imux_exit` change → `%subscription-changed` (a structural event) → the reconcile above,
        // catching up within ≤1s, background sessions included (`PaneStatusSubscription`).
        enqueue(PaneStatusSubscription.command)

        // Timed snapshot refresh: a safety net. The foreground command and `@imux_exit` are already pushed promptly by the subscription above; this catches the subscription's
        // blind spot (commands that live under one second, see `PaneStatusSubscription`), other snapshot fields that have no event
        // (such as `pane_current_path`), and the case where the subscription failed to be set up. It goes through the reconciler's existing `refreshNow`
        // (which calls `client.run` directly inside, the same path as a refresh triggered by structural events; no new direct-call site is added here);
        // it publishes only when the stable projection (excluding cursor / VT state / session_activity) changed. It refreshes even when the window is not visible, consistent with the command collector.
        // The connection may have changed generation between the two awaits above: a stale connect must not overwrite a newer connection's task reference.
        guard connectionEpoch == epoch else { return }
        healthRefreshTask?.cancel()
        healthRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.healthRefreshInterval)
                guard !Task.isCancelled, let self, self.connectionEpoch == epoch else { return }
                await reconciler.refreshNow(ignoringVolatile: true)
                // An error newly appearing while an old error is still on screen: the flag does not change, so only counting line numbers works (`scanErrorLines`).
                guard !Task.isCancelled, self.connectionEpoch == epoch else { return }
                await self.scanErrorLines(epoch: epoch)
            }
        }

        await refreshSnapshot()
        // By the time we get here the connection may already be dead: `%exit` tears it down on the spot in the event task, and the last step on
        // that path is writing the state as disconnected. A stale run must never keep writing below:
        // that would overwrite the just-written disconnected state with "Connected", and the recovery entry would vanish again
        // (this ordering was measured when running the tests with an M3 mutation).
        guard connectionEpoch == epoch else { return }
        // Record where we attached: `connect()` has already attached to bootstrap,
        // and without this step the first select(windowID:) would wrongly think the client is elsewhere and send a needless
        // switch-client.
        attachedSessionID = model.sessions.first { $0.name == bootstrap }?.sessionID
        model.setStatus(.connected(sessionName: bootstrap))
    }

    /// Switch session. It lands at the window level: after switching session we still must decide which of its windows to view.
    ///
    /// A sidebar click goes through `reveal(sessionID:)` to write the selection first, and
    /// `RootView`'s `.task(id: selectedSessionID)` only afterward gets here.
    public func select(sessionID: String) async throws {
        await withSelectionInFlight { await self.performSelect(sessionID: sessionID) }
    }

    /// Viewing a window = starting a new episode.
    ///
    /// Whether the screen is ready on return depends on when the sink arrives:
    /// - headless (already `bind`ed): wait synchronously for the rebuild to finish, ready on return;
    /// - GUI: the sink is bound by `makeNSView` slightly later, and the rebuild is triggered asynchronously via `onSinkBound`.
    public func select(windowID: String) async throws {
        await withSelectionInFlight { await self.performSelect(windowID: windowID) }
    }

    /// Bookkeeping for "a select is in flight", and run the postponed reconcile after the last one lands.
    ///
    /// Reconcile must yield to select, and the reason is not efficiency but the **contract**: when reconcile starts an episode it increments the
    /// epoch, which makes the in-flight select stale: that select then returns in place, while the caller
    /// (headless's "select returns = ready", the GUI's `.task`) thinks the screen is already good,
    /// when the rebuild is actually still running on the reconcile path. Measured symptom: when `select(sessionID:)` returns
    /// the sink holds not a single byte (stably reproducible under `swift test`).
    /// Yielding must not turn into losing: the postponed one is re-run here, not relying on "the next snapshot will still come".
    private func withSelectionInFlight(_ body: () async -> Void) async {
        selectionsInFlight += 1
        await body()
        selectionsInFlight -= 1
        guard selectionsInFlight == 0, deferredReconcile else { return }
        deferredReconcile = false
        await reconcileEpisode()
    }

    private func performSelect(sessionID: String) async {
        guard client != nil else { return }
        // The **connection epoch** and the **selection epoch** below block two different things, and both are needed:
        // the selection epoch blocks "a newer select has already arrived", the connection epoch blocks "the connection I was waiting on is already dead".
        // The latter matters especially on this path: after the connection dies, `teardownConnection` has just cleared the episode
        // coordinates, and a stale select waking up would write them again from the **previous connection's panes**
        // (the new server renumbers ids from `$0/@0/%0`, so what gets written is a set of wrong coordinates that happens to line up),
        // and the next connection's first episode would be swallowed by the idempotency guard.
        let epoch = connectionEpoch
        selectionGeneration += 1
        let generation = selectionGeneration
        model.select(sessionID: sessionID)
        await attach(sessionID: sessionID)
        guard connectionEpoch == epoch else { return }
        // Every in-place exit by an epoch guard must also repair two things on the way, and neither can be skipped:
        // - the model: the `selectedSessionID` already written synchronously this time is overwritten by the later one's paired write
        //   (`model.select(windowID:)` writes session+window in full in one go), and it is not rolled back here:
        //   rolling back to "the value before I came in" would displace the newer selection;
        // - the subscription: `switch-client` has already been sent, and the client must be brought back to the session actually being viewed.
        guard generation == selectionGeneration else {
            await reattachToSelectedSession(); return
        }
        // apply() lands selectedWindowID for the new session per the §4 fallback rule.
        await refreshSnapshot()
        guard connectionEpoch == epoch else { return }
        // Epoch guard: on rapid switching the late-resuming one must exit in place. Otherwise it would re-read the
        // selectedWindowID that already points elsewhere, and tear down and rebuild the just-started episode once.
        guard generation == selectionGeneration else {
            await reattachToSelectedSession(); return
        }
        guard let windowID = model.selectedWindowID else { return }
        // Call the inner one directly: the outer withSelectionInFlight has already booked this whole trip.
        await performSelect(windowID: windowID)
    }

    private func performSelect(windowID: String) async {
        // Idempotency guard: when already viewing this window and the live episode renders its active pane,
        // nothing needs doing. Without this guard, clicking an **already selected** tab would run the whole round of
        // detach → new PaneController → `.id()` change → new NSView → RIS + 2000-line
        // capture rebuild. Three concrete costs: the first click of a double-click rename first pays a needless full-screen rebuild;
        // the third click of a triple-click pays another (item 7 of the manual checklist requires that this must not happen);
        // and an operation that should cost nothing reopens the "keys lost when switching tabs" window
        // (between a new episode's creation and adopt, `handleInput` returns early).
        //
        // The criterion must look at both the model and the episode side, and neither can be dropped:
        // - `model.selectedWindowID == windowID` guarantees the model side has been written as a pair.
        //   Looking only at the episode, when `selectedWindowID` has been dragged elsewhere by a stale session switch
        //   while the episode still renders this window, the sole write entry `model.select(windowID:)`
        //   would be skipped, leaving the selection permanently in a split state.
        // - `activePane == visibleEpisodePaneID` guarantees the screen side is also in place.
        //   When `visibleEpisodePaneID` is nil (bootstrap, no episode started yet)
        //   the condition naturally fails, and the first episode is created as usual.
        // The two internal calls are unaffected: the inner call of `performSelect(sessionID:)` happens
        // after the session switch (the new session's pane ≠ the old episode's pane); `reconcileEpisode`
        // only calls when `target != current` anyway, which is the opposite of the second condition here.
        //
        // Phase 3 narrowed the criterion from "is the active pane still the same" to "is the **window** still the same":
        // changes of the pane set and geometry no longer change the episode and go through `syncGroup`'s incremental reconcile
        // (reason in `visibleEpisodeWindowID`). After narrowing this guard is stricter:
        // when an external `select-pane` changed the active pane, it used to needlessly change the episode once
        // (whole-group RIS + capture), and now it does nothing.
        if visibleEpisodeWindowID == windowID, model.selectedWindowID == windowID {
            return
        }
        // Connection epoch, same reason as `performSelect(sessionID:)`: `beginEpisode` writes
        // `visibleEpisodePaneID` and `paneController`, which are exactly what teardown just cleared.
        let epoch = connectionEpoch
        // The epoch increment must come **after** the guard: a needless increment would make the in-flight select
        // stale, which amounts to creating a real cancellation out of a zero-cost operation.
        selectionGeneration += 1
        let generation = selectionGeneration
        // The single write entry for selection: write (session, window) in full at once, reason in AppModel.select(windowID:).
        model.select(windowID: windowID)
        guard let window = model.snapshot?.windows.first(where: { $0.windowID == windowID }),
              !(model.snapshot?.panes(inWindow: windowID).isEmpty ?? true) else { return }
        // The subscription must follow the viewer: the control client only pushes %output for **the session it is attached to**
        // (measured: when viewing a window across sessions, not a single byte of the marker arrived within 5 seconds).
        // It comes before beginEpisode: `refresh-client -A` and the following rebuild both presuppose
        // "these panes are subscribed by us".
        if attachedSessionID != window.sessionID {
            await attach(sessionID: window.sessionID)
            // The generation may have changed during this round trip: the retired one stops here and starts no episode.
            guard generation == selectionGeneration else { return }
            // The connection may also have died during this round trip, and then an episode must not be started even more.
            guard connectionEpoch == epoch else { return }
        }
        beginEpisode(window: window)
        // On the headless path the sink was registered ahead by `bind(sink:)`, and here the rebuild runs to completion synchronously, so that
        // the caller's contract "select returns = ready" holds. On the GUI path the sink has not arrived yet,
        // so this trip does nothing, and `onSinkBound` triggers it later.
        await completeReadyPanes()
    }

    /// The control client was ended by tmux (`%exit`).
    ///
    /// Phase 2 made "an in-app action kills the session we are attached to" a reachable path for the first time
    /// (ending the last window, where the confirmation dialog even specifically guides the user into it), after which tmux detaches
    /// this control client → `%exit` → `TmuxControlClient.teardown()`. Before that this message
    /// fell into `default: break`, so the status bar still read "● tmux connected", the terminal was blank,
    /// the sidebar frozen, and every later command was silently swallowed by `try?`.
    ///
    /// The previous round only got as far as "telling the truth" (wiring up `.failed`), but a line of small text in the status bar is **not
    /// a way out**: the user still sees an interface that cannot be clicked. This round adds the way out, in three things:
    /// 1. tear the connection down cleanly (`teardownConnection`), so a reconnect starts from a clean state;
    /// 2. clear the model: leaving stale sessions/windows would leave a row of tabs on the UI that no longer
    ///    exist;
    /// 3. write the state as `.failed`, and `ContentView` gives "Reconnect" in the **terminal area**.
    private func noteControlClientExit(reason: String?) async {
        // The timeout is judged by iMux itself (a sentinel string) and shown translated; the rest are tmux's %exit reasons, given as is.
        let shown = reason == TmuxControlClient.stallExitReason
            ? L10n.tr("a command timed out with no reply", comment: "Disconnect reason") : reason
        let detail = shown?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        await teardownConnection()
        model.reset()
        model.setStatus(.failed(detail.isEmpty ? L10n.tr("Disconnected from tmux", comment: "Recovery page detail")
                                               : L10n.tr("Disconnected from tmux (\(detail))", comment: "Recovery page detail")))
    }

    /// Synchronously advance the epoch, so tasks **already queued** are voided on the spot.
    ///
    /// `shutdown()` also advances the epoch, but it is `async`, and cleanup often happens in a synchronous context
    /// (`defer`, `deinit`). There it cannot be awaited, so a `Task { … }` already queued would wake up only after the connection
    /// is fully torn down, and touch a connection that no longer exists as usual.
    ///
    /// Calling `invalidate()` first and then tearing down makes that task find it is stale when it wakes.
    func invalidate() { connectionEpoch += 1 }

    /// App exit.
    public func shutdown() async {
        await teardownConnection()
    }

    /// Tear a connection down cleanly: stop tasks, release the barrier, disconnect the client, and reset **all state
    /// whose lifetime spans connections**.
    ///
    /// "Reset" is what this method is really about, and the difference from the old `shutdown()`. The old implementation only stopped
    /// tasks without resetting state, because the connection was then established once and the process exited after teardown; once reconnects exist,
    /// every field not reset becomes "the new connection piled onto old wreckage". The reasons are given item by item in the
    /// comments below; the two that are **deliberately not reset** (`selectionsInFlight` / `selectionGeneration`)
    /// also have the reason written out in place.
    ///
    /// Deliberately **does not** kill the tmux server: sessions must keep living after the app is closed (§34).
    private func teardownConnection() async {
        // Advance the epoch first: from this line on, all tasks of the previous connection are stale. It must come first of all,
        // since they may wake from a suspension point at any moment, and the lines below are resetting the state they would write.
        connectionEpoch += 1

        eventTask?.cancel(); eventTask = nil
        reconcilerTask?.cancel(); reconcilerTask = nil
        healthRefreshTask?.cancel(); healthRefreshTask = nil
        resyncTask?.cancel(); resyncTask = nil
        pendingResync = []
        // Drop the pipe wholesale instead of resetting field by field: `shutdown()` finishes the stream, stops the pump, and releases
        // every caller still waiting on the barrier (not releasing = select hangs forever). After setting it to nil,
        // enqueue silently drops and the sequence number reads 0, the same state as "no connection"; why this
        // reset cannot be omitted is in the type comment of `CommandPipeline`.
        pipeline?.shutdown()
        pipeline = nil

        await dispatcher.finish()
        // The dispatcher is one-shot (see the property comment): swap in a new one, otherwise after a reconnect
        // all subscriptions would be empty streams.
        dispatcher = TmuxEventDispatcher()

        // **Do not restore `detach-on-destroy` here**: the disconnect flow must not wait for a server reply (a frozen
        // server never replies), and the original value stays in the marker on the server waiting for the exit cleanup; see `DetachOnDestroy`.
        await client?.disconnect()
        client = nil

        // Episode side: first retire the live controller (stop the debounce, clear paneID, after which all
        // %output falls through), then swap in a clean placeholder: **the swap is required**,
        // detaching alone is not enough. The retired one still carries the `onSinkBound`
        // closure installed by `beginEpisode`, and that closure captures the **previous connection's pane**. During the disconnect it is still
        // `paneController`, so on reconnect when the view re-binds the sink it would trigger it:
        // both guards of `completeEpisode` **hold at this point** (`controller === paneController`
        // because it has not been swapped, `paneID == nil` because it was just detached), so the old pane would be opened, adopted
        // and captured into the current controller: the pane with the same id in the new server
        // (ids are renumbered from %0, so collisions are the norm) would be fed in as what the user is looking at.
        // Size facts still hold across connections: they are properties of **this window of ours**, not the
        // "previous connection's coordinates" discussed below. If not carried over, after a reconnect the terminal stays at the new server's size,
        // and `GeometryReader`'s `.onChange(initial: true)` gets no second chance,
        // so the user would have to drag the window by hand to recover (the mirror image of the cold-start case, with the same root cause).
        // At this moment the pipeline is already nil, and the command triggered by `adopt` is silently dropped: that does not
        // matter: what actually sends it is the `adopt` in `beginEpisode` after the reconnect,
        // and all that is needed here is to **keep** the facts so that one has something to carry over.
        let inherited = paneGroup.sizeFacts
        // **Tear down one by one, not just the focused one and then removeAll**: that way the other groups' controllers
        // would all be missed, leaving a batch of orphans still holding sinks.
        for group in paneGroups.values { group.teardown() }
        paneGroups.removeAll()
        layoutEventStamp.removeAll()
        idleGroup = makePaneGroup(windowID: nil)
        idleGroup.adopt(inherited)
        placeholderController.detach()
        placeholderController = PaneController()
        placeholderController.sendCommand = { [weak self] command in self?.enqueue(command) }
        // These two are the "previous connection's coordinates", which in the new connection would become **wrong coordinates**, and
        // ones that happen to line up: the new server's ids also start numbering from $0/@0/%0.
        // - `visibleEpisodeWindowID` is not cleared: the first select after reconnect would be taken by the idempotency guard
        //   as "already viewing this window" and return directly, the episode would never be created, and the UI goes all black.
        // - `attachedSessionID` is not cleared: after reconnect `performSelect` would think the client is already
        //   attached to the target session, skip `switch-client`, and the pane would receive no %output.
        visibleEpisodeWindowID = nil
        attachedSessionID = nil
        // Cross-connection activity records are meaningless: the new server's window ids renumber from @0,
        // and keeping them leaves a batch of wrong marks that happen to line up.
        activity.reset()
        health.reset()
        // The debt belongs to the previous connection: keeping it would run a needless reconcile when the first select lands after reconnect.
        deferredReconcile = false
        // **Deliberately not resetting** `selectionsInFlight`: it is added and subtracted in pairs by `withSelectionInFlight`,
        // and the select in flight will subtract it back when it returns. Zeroing it here would
        // let that subtraction push it to -1, after which `selectionsInFlight == 0` never holds again,
        // and the postponed reconcile is never re-run.
        // **Deliberately not resetting** `selectionGeneration`: it only means something if it increases monotonically. Zeroing it would
        // create an ABA: an old select parked on a tmux round trip wakes up holding epoch 5, while the new connection's
        // epoch has just climbed back to 5, so the guard cannot tell it is stale, and it tears down and rebuilds the new episode as usual.
        // **Deliberately not resetting** `externalSink`: it is the render target registered by the headless path
        // (tests/scripts bind it before `start()`), its semantics are "registered", not "part of this connection",
        // and clearing it would leave nobody to receive the screen after a reconnect.
    }

    /// View a session: select it and land on its active window (spec 2026-10-15 §1 rule 2).
    ///
    /// **It must go through the paired write entry.** Writing only the session half leaves `selectedWindowID` on the previous
    /// session's window, and the episode that follows would start on the wrong window: "click B, land on A"
    /// (see the comment on `AppModel.select(windowID:)`). Afterward `RootView`'s
    /// `.task(id: selectedSessionID)` does `switch-client` over and starts the episode.
    public func reveal(sessionID: String) {
        if let window = model.activeWindow(in: sessionID)?.windowID {
            model.select(windowID: window)
        } else {
            model.select(sessionID: sessionID)
        }
    }

    // MARK: - Control client attach

    /// Make the control client attach to the given session.
    private func attach(sessionID: String) async {
        guard let client else { return }
        let epoch = connectionEpoch
        let response = try? await client.run("switch-client -t \(sessionID)")
        // On failure (the session was just killed externally, say) **do not book it**: better to retry next time
        // than leave a wrong ledger entry of "I thought I had switched over", which would make every later select
        // skip the switch, and the screen would never receive %output again.
        guard let response, !response.isError else { return }
        // The connection has changed generation: this bookkeeping belongs to the previous connection. Writing it would make the new connection think the client is already
        // attached to the target session (the new server's session ids also start from $0, so they can collide),
        // skipping `switch-client`, and the pane would never receive %output.
        guard connectionEpoch == epoch else { return }
        attachedSessionID = sessionID
    }

    /// Bring the control client back to the session "the model says is being viewed right now".
    ///
    /// Used on a session switch blocked by an epoch guard: `switch-client` has already been sent, the command cannot
    /// be withdrawn, and the client is now attached to a session nobody is viewing. If not brought back, the pane being viewed
    /// receives no `%output`: the screen stays on the capture rebuild's screen and never moves again.
    private func reattachToSelectedSession() async {
        guard let sid = model.selectedSessionID, attachedSessionID != sid else { return }
        await attach(sessionID: sid)
    }

    // MARK: - Reconciling external changes

    /// After a snapshot lands, make the screen catch up with external changes. **Two branches, costs three orders of magnitude apart**:
    ///
    /// - the selected window changed (the original was killed, or fell back after its session was killed)
    ///   → change episode: close the whole group's streams, new group, capture-rebuild one by one.
    /// - still the same window, only panes added / removed or geometry changed (external split / kill-pane /
    ///   divider drag / another client changed the size) → **incremental reconcile**: new panes rebuild individually,
    ///   departed panes unsubscribe, and the remaining panes **replay not a single byte**.
    ///
    /// This is the **only** path by which the screen self-heals after an external change: `apply()` only changes the model and does not touch the episode.
    ///
    /// **Why it does not self-excite** (reconcile itself sends commands, and the commands bring new snapshots). Phase 2's
    /// argument, point 3, explicitly depended on "geometry is not in the criterion", and splits turned geometry into a high-frequency event,
    /// so the argument had to be walked through again: the conclusion is unchanged, the reasons are different:
    ///
    /// 1. **The criterion looks only at the window**. Only when `visibleEpisodeWindowID != selectedWindowID` does it
    ///    change episode, and the first thing `beginEpisode` does is set the former to the latter,
    ///    so it is necessarily false afterward. Geometry and the pane set are simply not in this criterion.
    /// 2. **The incremental branch sends no structural commands**. `syncGroup` can only send `refresh-client -A`
    ///    (when adding / removing panes) and `capture-pane` (rebuilding a new pane), and neither is a structural
    ///    event, so neither brings a new snapshot. Pure geometry changes (the vast majority of frames in a divider drag) send no command at all.
    /// 3. So the only thing that can make the criterion true again is **the user or an external client** moving the window once more,
    ///    not our own commands. The `resize-pane` sent by a divider drag does bring
    ///    `%layout-change` and a new snapshot, but it goes along the branch of point 2, which cannot send a new
    ///    `resize-pane`: it stops after one round.
    /// 4. The loop body is serial: `for await` does not take the next snapshot before this one returns, so no reentrancy.
    private func reconcileEpisode() async {
        // A select is in flight: yield, but record the debt: after it lands `withSelectionInFlight`
        // runs one more. It cannot simply be dropped: the reconciler only sends a new snapshot when the snapshot **changes**,
        // and the dropped one may not get another chance.
        guard selectionsInFlight == 0 else { deferredReconcile = true; return }
        // **Reconcile is a repair tool, not a bootstrap tool**: it only repairs an episode that already exists and is not responsible for starting the first.
        // Starting the first is the caller's business (the GUI's `.task(id:)`, an explicit select in tests).
        // Starting it from here would collide with the select in flight: each side starts an episode,
        // the earlier one is blocked by the identity guard after drain and the whole rebuild is voided; the measured consequence is that
        // the displaced rebuild fed **A's screen** into B's sink, which was bound later,
        // and the user saw A's content in B's terminal (two variants reproduced under `swift test`).
        guard let episodeWindow = visibleEpisodeWindowID,
              let windowID = model.selectedWindowID else { return }
        guard windowID == episodeWindow else {
            try? await select(windowID: windowID)
            return
        }
        // Reconcile covers the on-screen window (at most one).
        //
        // The "does not self-excite" argument of point 2 above still holds: `syncGroup` can only send
        // `refresh-client -A` and `capture-pane`, neither a structural event, so neither brings a new snapshot.
        for visible in model.visibleWindowIDs {
            ensureGroup(forWindow: visible,
                        sessionID: model.snapshot?.windows
                            .first { $0.windowID == visible }?.sessionID,
                        inheriting: paneGroup.sizeFacts)
            syncGroup(windowID: visible)
        }
        await completeReadyPanes()
    }

    /// The kinds of message the event task (`eventTask` in `connect`) handles, matching its switch one to one.
    nonisolated static func isRenderEvent(_ message: ControlMessage) -> Bool {
        switch message {
        case .output, .extendedOutput, .layoutChange, .exit: true
        default: false
        }
    }

    // MARK: - Command outlet

    /// The only outlet for all fire-and-forget commands. When the pipe is absent (before start / after teardown)
    /// it silently drops; reason in `CommandPipeline.enqueue`.
    func enqueue(_ command: String) {
        pipeline?.enqueue(command)
    }

    /// Send a command directly around the pipe, **wait for tmux's reply before returning**, and hand the reply back to the caller as is.
    ///
    /// There is only one reason it exists: window CRUD (`new-window` / `rename-window` /
    /// `kill-window`) must be followed immediately by a `refreshSnapshot()`, while the pipe is
    /// fire-and-forget: pulling a snapshot right after `enqueue` gets the one from **before** the command took effect.
    ///
    /// This is the cut that shrinks `client`'s exposed surface to the minimum: what callers want is "send one command,
    /// wait for it to land, know whether it succeeded", not the client object itself. Giving them a narrow outlet that takes only a string
    /// and returns only `CommandResponse?` means `IMuxSession+Windows.swift` can never again
    /// touch `client` (the around-the-pipe entry that caused the §15.4 bug).
    ///
    /// - Returns: `nil` = this round trip itself failed (`client` is absent, or an error was thrown,
    ///   e.g. the connection is already gone); otherwise tmux's reply is returned as is, and the caller looks at `isError`
    ///   to decide whether to surface `AppModel.notice` (T4: window operation failures are no longer silent).
    ///   **Deliberately not `@discardableResult`**: the theme of this rework is "failures must not
    ///   be silent", and now all three callers take the return value; by not opening a convenient door here,
    ///   any new caller who wants to drop the result with `try?` as before will be stopped by the compiler first.
    ///
    /// Warning: send only **structural** commands. Any command that has an ordering relation with pane subscriptions or input bytes must go through
    /// `enqueue`: there is no happens-before between the two paths, and a direct one would overtake the one in the pipe
    /// (the original bug of §15.4: `-A on` overtook `-A off`, the pane's stream closed permanently = all black).
    func runDirect(_ command: String) async -> CommandResponse? {
        try? await client?.run(command)
    }

    /// Wait until "every command enqueued so far has been answered by tmux".
    /// Why this barrier is a necessity of §15.4: see `CommandPipeline.drain()`.
    /// internal rather than private: `completeEpisode` moved out, see `IMuxSession+Episode.swift`.
    func drainCommands() async {
        await pipeline?.drain()
    }

    /// Read-only forwarding of the pipe's sequence numbers. Tests read them to assert "the sequence numbers reset with the connection", and the reset
    /// is now borne by "swapping the pipeline instance": no pipe = no command on the way = 0.
    var enqueuedSeq: Int { pipeline?.enqueuedSeq ?? 0 }
    var completedSeq: Int { pipeline?.completedSeq ?? 0 }

    /// Test entry for `enqueue`: verifying FIFO ordering requires stuffing commands into the pipe from outside.
    func testEnqueue(_ command: String) {
        enqueue(command)
    }

    /// 3 seconds: status marks need not be real-time, and `list-panes -a` once per second is wasted load on a large server (spec §3.2).
    static let healthRefreshInterval: Duration = SessionHealth.refreshInterval

    func refreshSnapshot() async {
        guard let client else { return }
        let epoch = connectionEpoch
        guard let snapshot = try? await TmuxSnapshot.fetch(using: client) else { return }
        // The connection may have died during this round trip, and the model may already be emptied. A stale snapshot would stuff a whole set of
        // no-longer-existing sessions/windows back into the model, and the UI would again be full of tabs that cannot be clicked.
        guard connectionEpoch == epoch else { return }
        applySnapshot(snapshot)
    }

    /// The landing order shared by the two snapshot entries (the reconcile loop, `refreshSnapshot`).
    private func applySnapshot(_ snapshot: TmuxSnapshot) {
        model.apply(snapshot)
        activity.noteSnapshot(snapshot)
        health.observe(snapshot: snapshot, viewing: model.selectedSessionID)
        onSnapshotApplied?()
    }

    /// Find a session name that can be attached. Pick the one with the largest `session_last_attached`, see `BootstrapSession`.
    ///
    /// - Returns: nil = **no session can be attached**. Here "the server is absent"
    ///   and "the server is there but has no session at all" are deliberately merged into one result, because to the user they are the same
    ///   thing (the fix is the same: run `tmux new -s <name>` in a terminal, which also starts the server along the way),
    ///   and the two states are hard to tell apart in tmux anyway: when the last session disappears
    ///   the server exits by itself, and "alive but empty" is only a transitional state.
    /// - Throws: the tmux process cannot start at all (bad path, no execute permission): that is a real error,
    ///   not an empty state; when nothing returns within `commandTimeout` it throws `FirstSessionError.unresponsive`.
    ///   This used to wait synchronously on the main thread until it exited, and with a frozen server the UI hung permanently.
    ///   Why not `SystemProcessRunner`: see `BoundedSubprocess.captureOffMainThread`.
    /// Along the way it also asks the server's version and pid (`BootstrapProbe`), needed on a version mismatch.
    /// `FirstSessionError.incompatible`: this tmux cannot talk to the server (`TmuxVersionMismatch`).
    private func firstSessionName(tmuxPath: String) async throws -> BootstrapProbe {
        guard let reply = try await BoundedSubprocess.runOffMainThread(
            tmuxPath, ["-L", socketName, "list-sessions", "-F", BootstrapProbe.format],
            captureStderr: true, timeout: commandTimeout)
        else { throw FirstSessionError.unresponsive }
        if reply.status != 0, TmuxVersionMismatch.isIncompatibleReply(reply.stderr) {
            throw FirstSessionError.incompatible
        }
        // The remaining non-zero exit codes ("no server running on ...") take the same path as empty output: both are
        // "no session can be attached".
        return BootstrapProbe.parse(reply.stdout)
    }

    private enum FirstSessionError: Error {
        case unresponsive
        case incompatible
    }
}
