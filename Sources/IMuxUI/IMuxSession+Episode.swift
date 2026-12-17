import CoreGraphics
import TmuxCore
import TmuxRender

// MARK: - Episode lifecycle

/// The start and end of one "looking at a window".
///
/// In Phase 2 an episode = **one pane**, and only one controller needed to be built here; from Phase 3
/// an episode = **one window's group of panes**, so it splits into three layers:
///
/// - `beginEpisode(window:)`: switch window. The old group is retired as a whole with its streams closed, and a new group starts.
/// - `syncGroup(windowID:)`: incremental reconciliation within the same window. New panes subscribe + rebuild,
///   departed panes unsubscribe, and **a remaining pane replays not a single byte**. Dragging a divider takes this path,
///   and with a pure geometry change it does not send even one command.
/// - `completePane(pane:controller:)`: rebuild of a single pane. When the sink arrives is decided by the view,
///   so each pane completes on its own, without waiting for others.
///
/// The reason for moving it to a separate file is still line count: `IMuxSession.swift` sits against this project's self-imposed 800-line cap.
/// The cost is that several members were loosened from `private` to `internal` — they are **not** new entry points for outsiders,
/// please keep the constraint "within the `IMuxUI` target there is no third caller besides `IMuxSession.swift` and this file"
/// (the narrow `@testable` exit for tests is not counted).
extension IMuxSession {
    /// Build a wired-up group. Every connection and every window switch uses a new instance — reset comes from swapping the instance,
    /// not from zeroing fields one by one (the same technique as `CommandPipeline`).
    /// - Parameter windowID: which window this group draws. `nil` = `idleGroup`
    ///   (the placeholder when there is no episode yet), which corresponds to no window.
    func makePaneGroup(windowID: String?) -> PaneGroupController {
        let group = PaneGroupController(makeController: { [weak self] in
            let controller = PaneController()
            controller.sendCommand = { [weak self] command in self?.enqueue(command) }
            controller.onBeforeInput = { [weak self] in self?.selectFocusIfNeeded() }
            controller.onRawEcho = { [weak self, weak controller] in
                guard let self, let paneID = controller?.paneID else { return }
                self.reportRawEcho(paneID: paneID)
            }
            // The view's measurement has only one purpose: to back out the cell size. It **must not** be used to resize anything
            // — under split panes one pane's view is just a piece of the grid (see `PaneController`).
            // It is not recorded for the captured group but **sent to every group**: the cell size is decided by the font and is a global
            // fact, and one reported by a retired controller is equally valid; the earlier it is obtained the earlier layout can happen.
            // Why "every group" rather than "the focused group", see `noteCellSize`.
            controller.onViewMetrics = { [weak self] cols, rows, viewSize in
                guard let self, let viewSize, cols > 0, rows > 0 else { return }
                self.noteCellSize(
                    CGSize(width: viewSize.width / CGFloat(cols),
                           height: viewSize.height / CGFloat(rows)))
            }
            return controller
        })
        // The group is the **only** outlet of size (§50): the pane level sends no size command.
        //
        // Only the episode's group is entitled to send `refresh-client -C`: if every group sent it, that would be N
        // commands overwriting one another (after single-window, the client size is the size of the window on screen).
        group.onClientGrid = { [weak self, weak group] cols, rows in
            guard let self, let group else { return }
            guard self.paneGroup === group else { return }
            self.enqueue("refresh-client -C \(cols)x\(rows)")
        }
        return group
    }

    /// Switch window: the old group is retired and a new group starts.
    ///
    /// **The old group no longer closes its streams** (since Phase 4a). It used to send `-A off` to each old pane here
    /// to realize §13 "pay only for what is visible", but T0 measured: once the stream is closed tmux does not even read the pty,
    /// so "whether a background tab has new output" is **simply unknowable** — and that is the visibility an agent
    /// workflow needs most. The trade-off and its cost are recorded on `sweepIsGone`.
    func beginEpisode(window: TmuxWindowInfo) {
        // Size is a property of the **window**, not of the episode: switching tabs must not send the terminal back to tmux's
        // old size. And the `.onChange(initial: true)` on the view side fires only once when the GeometryReader
        // appears, and the new group will not get a second one — so it is inherited here from the previous group.
        let inherited = paneGroup.sizeFacts

        // There is only one window on screen (spec 2026-10-15 §1): all other groups are retired.
        for wid in paneGroups.keys where wid != window.windowID { retireGroup(wid) }
        // **This block must be rebuilt**: the episode's contract is whole-group retirement + a new group + capture-restore one by one
        // (§15.4 atomic rebuild / §13 never share terminal state).
        paneGroups[window.windowID]?.teardown()
        paneGroups.removeValue(forKey: window.windowID)
        // A new group has no "event established" state to guard; leaving the old timestamp would only make it ignore the zoomed state in the snapshot.
        layoutEventStamp.removeValue(forKey: window.windowID)
        let group = ensureGroup(forWindow: window.windowID, sessionID: window.sessionID,
                                inheriting: inherited)
        visibleEpisodeWindowID = window.windowID
        // **Report the size once more.** `ensureGroup` first `adopt`s and only afterwards (the next line) sets
        // `visibleEpisodeWindowID`: the first `refresh-client -C` triggered by `adopt`, when passing the `paneGroup === group` guard of
        // `makePaneGroup`, finds this group is not yet the one on screen
        // and is swallowed. Now that `visibleEpisodeWindowID` is set, go through again with its own facts,
        // and the guard will let it pass.
        group.adopt(group.sizeFacts)
        // The window being looked at is never marked, and switching to it clears any mark it already has.
        activity.markViewing(window.windowID)
        health.markViewing(window.sessionID)

        // The shared judgment must come **before** seeding: the new group's `isSharedWithOtherClients` starts from
        // false, and the floating hint line "size decided by other clients" presupposes it
        // (`isLetterboxed`). With the order reversed it would flash a falsehood.
        //
        // ⚠️ This used to say "seeding first would snatch away a size set by someone else (§58 explicitly forbids it)" —
        // **no longer holds**: v0.3 removed the suppression "do not report size when shared", and iMux reports as usual.
        // But the size does not "belong to iMux": the pins are gone, the window size is arbitrated by `window-size latest`,
        // and the most recently active client decides; when another client attaches at the same time letterbox is the norm
        // (the floating hint at the bottom right of the terminal area explains it per `isLetterboxed`).
        syncGroup(windowID: window.windowID)
    }

    /// The fast path of `%layout-change`: **take the geometry directly from the event**.
    ///
    /// This is the key to how dragging the window feels. The event itself carries the complete layout string, whereas the old approach treated it
    /// as a signal that "something happened" and then ran a whole round of "reconciliation debounce 30ms → three list round trips
    /// → parse → apply" to get the geometry. That round was spread over every frame of the drag, and the manual-acceptance verbatim was
    /// "jerky / still not quite following the hand". iTerm2's tmux integration parses exactly this string directly.
    ///
    /// **It takes only the pure-geometry path**: as soon as the pane set changes it exits in place, handing over to the reconciliation's snapshot path.
    /// Rebuilding a new pane needs VT state (`alternate_on`, cursor, mouse modes…),
    /// none of which is in the layout string; using it to start an episode would rebuild a screen of wrong things.
    ///
    /// It **does not fight** the snapshot path: the reconciliation's fetch happens after the event, and the tmux state it reads
    /// can only be newer, never older, so when it lands the geometry agrees with what is applied here, and `apply` reports "no change".
    func applyLayout(window: String, layout: String, zoomedPaneID: String? = nil) {
        // Look up the group by window, no longer recognizing only the focused one: `%layout-change` arrives for **any**
        // window, not necessarily the one on screen.
        guard let group = paneGroups[window],
              let grid = TmuxLayout.parse(layout) else { return }
        guard Set(grid.panes.map(\.paneID)) == Set(group.paneIDs) else { return }
        layoutEventStamp[window] = DispatchTime.now().uptimeNanoseconds
        let change = group.apply(grid, activePaneID: group.focusedPaneID, zoomedPaneID: zoomedPaneID)
        scheduleResync(change.resized)
    }

    /// Realign only after the size has been stable this long: while dragging the window `%layout-change` comes about 30 times a second (throttling see
    /// `PaneGroupController.scheduleReport`), and capturing on each one is wasted work; the redraw a foreground program does on receiving
    /// SIGWINCH mostly lands in tmux within this time too.
    static let resyncDelay: Duration = .milliseconds(150)

    /// For a pane whose size changed, once the size is stable **realign the screen with tmux**.
    ///
    /// A matching grid (`TerminalGridSyncTests`) is not enough: when a pane resizes, tmux and SwiftTerm each move existing rows by
    /// their own rules. When growing taller tmux pulls back from scrolled-away history, and when shrinking it deletes from the bottom up to the cursor
    /// (it remembers which history was cleared); SwiftTerm's rules differ, and reflow on a width change differs on the two sides too.
    /// So the row count is the same but the content is shifted by one row as a whole (measured: after 42 → 46 rows the tmux cursor was on row 44 and iMux's on
    /// row 45, all 46 rows offset), and rows tmux no longer has stay on screen — that is how the green status bar of the tmux on the ssh remote end
    /// below the prompt in the user screenshot of 2026-10-16 came about. tmux is the sole truth, so we do not imitate
    /// its rules, and go straight through the episode rebuild path (close the stream → capture → open the stream) to grab the screen again.
    ///
    /// The cost: after each size stabilizes, each changed pane is captured once (with 2000 lines of history); the scrollback position returns to the bottom;
    /// `%output` in the rebuild window may still be lost as before (I2 in `completePane`) — tmux has already reflowed to the new size
    /// before the capture, and only those few milliseconds are lost.
    func scheduleResync(_ panes: [String]) {
        guard !panes.isEmpty else { return }
        pendingResync.formUnion(panes)
        resyncTask?.cancel()
        let epoch = connectionEpoch
        resyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.resyncDelay)
            guard !Task.isCancelled, let self, self.connectionEpoch == epoch else { return }
            await self.resyncPendingPanes(epoch: epoch)
        }
    }

    private func resyncPendingPanes(epoch: Int) async {
        let panes = pendingResync
        pendingResync = []
        // The size must be read fresh: `PaneStateRestorer.restore` first fixes the grid by `pane.width/height`.
        await refreshSnapshot()
        for paneID in panes {
            guard connectionEpoch == epoch,
                  let pane = model.snapshot?.pane(paneID),
                  let group = paneGroups[pane.windowID],
                  let controller = group.controller(for: paneID),
                  controller.sink != nil else { continue }
            // `beginRestore` closes the stream and re-releases the one-shot claim, and only then will `completePane` run again.
            controller.beginRestore()
            await completePane(pane: pane, controller: controller)
        }
    }

    /// Make sure this window has a group, and **a newly built group must get what it should get**: the shared flag and
    /// the size facts. If a group already exists, return it as is and never overwrite — its own container size is right,
    /// and applying the focused group's would paste someone else's size onto it.
    ///
    /// The size facts are inherited from **the current focused group**. On a cold start the focused group is `idleGroup`, which holds
    /// the container size the `GeometryReader` delivered first — this chain is the core of e845983; do not take it apart.
    @discardableResult
    func ensureGroup(forWindow windowID: String, sessionID: String?,
                     inheriting inherited: PaneGroupController.SizeFacts)
        -> PaneGroupController {
        if let existing = paneGroups[windowID] { return existing }
        let created = group(for: windowID)
        let session = sessionID.flatMap { sid in
            model.sessions.first { $0.sessionID == sid }
        }
        created.setSharedWithOtherClients(
            session?.isSharedWithOthers(includingSelf: true) ?? false)
        // `adopt` brings a `refresh-client -C`, and the guard of `makePaneGroup` decides whether to send it.
        created.adopt(inherited)
        return created
    }

    /// The cell size is **sent to every group**, not only the focused one.
    ///
    /// It is a global fact (same font, same cell size), and every group needs it to convert the pixels of its own piece
    /// into a cell count — `clientGrid(for:)` returns nil without a cell size, and that group then
    /// cannot report any size at all.
    ///
    /// The cell size is a global fact, sent to every group (one reported by a retired controller is equally valid).
    func noteCellSize(_ size: CGSize) {
        idleGroup.noteCellSize(size)
        for group in paneGroups.values { group.noteCellSize(size) }
    }

    /// A group retires: stop the controller and remove it from the table.
    func retireGroup(_ windowID: String) {
        paneGroups[windowID]?.teardown()
        paneGroups.removeValue(forKey: windowID)
        layoutEventStamp.removeValue(forKey: windowID)
    }

    /// Get this window's pane group, **building one on the spot if there is none**.
    ///
    /// It does not return silently when there is no group: the semantics of `syncGroup` is "make this window's group match the snapshot",
    /// and "I asked you to reconcile and you did nothing" is a failure shape harder to track down than doing it wrong. Tests rely on this too —
    /// `PortFlowTests` has five places that call `syncGroup(windowID:)` directly with zero tmux connections
    /// to fill in the geometry, never going through `beginEpisode`.
    ///
    /// On the production path it in fact cannot build a new group: the three call sites (`beginEpisode`, the `windowID == episodeWindow` branch of `reconcileEpisode`,
    /// and after a split) all get a window that already has a group.
    func group(for windowID: String) -> PaneGroupController {
        if let existing = paneGroups[windowID] { return existing }
        let created = makePaneGroup(windowID: windowID)
        paneGroups[windowID] = created
        return created
    }

    /// Incremental reconciliation within the same window. **This path does not switch episode**.
    ///
    /// Make this window's group match the latest snapshot: apply the grid and zoomed state (`apply`), new panes
    /// send `-A on` to subscribe and get the rebuild trigger attached; departed panes only make the port detector forget them, **without closing the stream**
    /// (`-A off` and sweep were deleted in Phase 4a, reason see `beginEpisode` and the comments below).
    /// Fully synchronous, never crossing an `await`, and all commands go through the same FIFO pipeline, so there is no generation-switch window.
    /// When the snapshot sequence is earlier than the latest layout event, the zoomed state and the active pane go by the event (see `layoutEventStamp`).
    func syncGroup(windowID: String) {
        guard let snapshot = model.snapshot else { return }
        let panes = snapshot.panes(inWindow: windowID)
        guard !panes.isEmpty else { return }
        // **Operate on this window's own group, not "the focused group".** Before, the two were always identical, so the
        // difference could not be seen; holding a windowID yet modifying the episode's group would apply A's pane layout
        // onto B's terminal.
        let group = group(for: windowID)
        let window = snapshot.windows.first { $0.windowID == windowID }
        var activePane = panes.first(where: \.isActive)?.paneID
        // Zoomed state: the zoomed pane that list-panes reports is the whole window while the rest are their pre-zoom rectangles (measured on tmux 3.6a,
        // the two overlap), which cannot be assembled into one grid. The complete layout is taken from `window_layout` — under zoom it is still the pre-zoom one;
        // the zoomed one is always the active pane (tmux 3.3 `window_zoom` first sets the target to active).
        let snapshotZoomed = window?.isZoomed == true
        var zoomed = snapshotZoomed ? activePane : nil
        // For a snapshot whose sequence is earlier than the latest layout event, both the zoomed state and the active pane may be stale (measured order:
        // arrow key → select-pane restores → `%layout-change` without Z arrives first → the snapshot taken before select-pane
        // arrives later, and `apply` under zoom forces focus = the zoomed pane, writing the focus back).
        // These two (`zoomedPaneID`, `activePaneID`) go by the group state the event already established; the pane set and
        // geometry still come from the snapshot, while the grid source **looks only at the snapshot's own zoom flag** (below), not the deferred zoomed:
        // in a stale zoomed snapshot the rectangles of list-panes overlap, so `window_layout` must still be used.
        // Sequence 0 = hand-built, not taking part in ordering (same as `AppModel.apply`).
        if snapshot.sequence != 0, let stamp = layoutEventStamp[windowID],
           snapshot.sequence < stamp {
            zoomed = group.zoomedPaneID
            activePane = group.focusedPaneID
        }
        let grid = (snapshotZoomed ? window.flatMap { TmuxLayout.parse($0.layout) } : nil)
            ?? WindowGrid(panes: panes.map(\.rect))
        let change = group.apply(grid, activePaneID: activePane, zoomedPaneID: zoomed)
        scheduleResync(change.resized)

        // A pure geometry change (the vast majority of frames while dragging a divider) ends here — not a single command is sent.
        // The "no self-excitation" of `reconcileEpisode` relies on exactly this.
        guard !change.added.isEmpty || !change.removed.isEmpty else { return }

        // A departed pane **does not close its stream**: it may merely have moved to another window (still alive), and closing it would
        // make that tab's activity mark never light up (the `-A off` removed along with sweep in Phase 4a
        // was right here). A pane that was really killed needs no closing from us.
        for paneID in change.removed {
            // But **the port detector's state must still be forgotten**: it accumulates by paneID (buffers / cooldown)
            // and never expires on its own, while tmux pane ids increase monotonically, so without clearing it grows without bound in a long session.
            // This is the sole source of the event "a pane left its window's pane set"
            // — not "switched away and no longer visible": a pure tab switch goes through beginEpisode and not here,
            // and those panes are very likely still alive and must not be forgotten.
            ports.forget(pane: paneID)
        }
        for paneID in change.added {
            enqueue("refresh-client -A '\(paneID):on'")
            guard let pane = panes.first(where: { $0.paneID == paneID }),
                  let controller = group.controller(for: paneID) else { continue }
            prepare(controller, for: pane)
        }
    }

    /// Attach the rebuild trigger to a new pane's controller.
    ///
    /// Both paths can trigger a rebuild and neither can be omitted: under the GUI the sink is delivered later by `makeNSView`,
    /// going through `onSinkBound`; headless, the sink is registered ahead of time by `bind(sink:)`,
    /// and `completeReadyPanes()` runs it to completion synchronously.
    private func prepare(_ controller: PaneController, for pane: TmuxPaneInfo) {
        // Weak reference to the controller: the closure hangs on the controller itself, and a strong reference would form a cycle,
        // so after the view is replaced the old episode would never be released.
        controller.onSinkBound = { [weak self, weak controller] in
            guard let controller else { return }
            Task { @MainActor [weak self] in
                await self?.completePane(pane: pane, controller: controller)
            }
        }
        // The headless registered sink is given only to the focused pane (reason see `bind(sink:)`).
        if let externalSink, pane.paneID == paneGroup.focusedPaneID {
            controller.bind(sink: externalSink)
        }
    }

    /// Run to completion all panes whose sink is in place right now but have not been rebuilt yet.
    ///
    /// **It scans every pane of the window on screen, not only the focused pane.** The gate of the other panes was already
    /// closed by `beginRestore()` in `apply` — if the scan misses them no one will ever come to open it, and that pane
    /// stays all black from then on (see the identity-guard comment in `completePane`).
    func completeReadyPanes() async {
        guard let snapshot = model.snapshot else { return }
        // First collect the (pane, controller) pairs and then run: `completePane` has an await,
        // during which `paneGroups` may be rewritten by a generation swap, and awaiting while iterating would be iterating a dictionary that is changing.
        // The identity guard will block, on our behalf, those that became invalid in the meantime.
        let pending = model.visibleWindowIDs.flatMap { windowID -> [(TmuxPaneInfo, PaneController)] in
            guard let group = paneGroups[windowID] else { return [] }
            return group.paneIDs.compactMap { paneID in
                guard let controller = group.controller(for: paneID),
                      controller.sink != nil,
                      let pane = snapshot.pane(paneID) else { return nil }
                return (pane, controller)
            }
        }
        for (pane, controller) in pending {
            await completePane(pane: pane, controller: controller)
        }
    }

    /// Rebuild of a single pane: open the stream → align the size → capture → open the gate.
    ///
    /// Two guards, neither can be dropped:
    /// - The **identity guard** blocks **old closures that arrive only after a generation swap**. Under the GUI the sink arrives late,
    ///   and group A's callback may well run after group B has taken over.
    /// - `claimRestore()` blocks the same pane being rebuilt twice (the headless synchronous call +
    ///   the asynchronous callback of `onSinkBound` both reach here). It is a one-shot test-and-set,
    ///   not a plain flag read — the two paths may both see "not started yet" within the same tick.
    ///
    /// **The identity guard goes by this pane's own group (`paneGroups[pane.windowID]`),
    /// not `paneGroup`.** `PaneGroupController.apply` has already sent the new pane
    /// `beginRestore()` (stream closed, §15.4), and `endRestore()` comes only at the end of this method —
    /// a misjudging guard means the gate never opens: no initial screen, and later `%output` is also swallowed by
    /// `withheldWhileRestoring`.
    func completePane(pane: TmuxPaneInfo, controller: PaneController) async {
        guard let client,
              let owner = paneGroups[pane.windowID],
              owner.controller(for: pane.paneID) === controller,
              controller.claimRestore() else { return }

        // The shared flag is used only to explain "why it does not fill the area" and no longer suppresses reporting (the v0.3 revision of §58).
        // session_attached is a client count, and we count as one ourselves.
        // Set it on **its own group**: it is the source of the wording for "why this block does not fill the area",
        // and setting it on the focused group would use A's shared state to explain B's screen.
        let session = model.sessions.first { $0.sessionID == pane.sessionID }
        owner.setSharedWithOtherClients(
            session?.isSharedWithOthers(includingSelf: true) ?? false)

        // Opening the stream must precede capture (§15.4): wait until `-A on` has really been dequeued and answered by tmux,
        // and only then let PaneStateRestorer capture. Reason see `CommandPipeline.drain()`.
        //
        // The pipeline is FIFO: the `refresh-client -C` that `beginEpisode`'s adopt queued through `onClientGrid`
        // also lands in this drain.
        await drainCommands()

        // The size must land before capture: otherwise an 80x24 screen would be rebuilt into a big window,
        // and the user would see an old image shrunk into a corner. Here we bypass the pipeline, send directly and wait for the reply, because
        // a snapshot at the new size is pulled right below — going through enqueue would pull the one from before it took effect.
        //
        // The criterion is "this pane's own group", and the two things are handled separately:
        //
        // - **Pulling the snapshot**: the condition is `owner.requestedGrid != nil`, i.e. this group has reported a size and
        //   `refresh-client -C` has already changed the window's size. The `pane` in hand has the width and height from before the
        //   resize; not re-reading would rebuild a screen at the old size into the new size.
        //   **It must not be changed to re-read unconditionally**: when no size was ever reported it is a wasted trip.
        // - **Only the episode's group is entitled to send `refresh-client -C`** (the same criterion as
        //   `onClientGrid` of `makePaneGroup`): other groups sending it would be commands overwriting each other.
        var target = pane
        if let want = owner.requestedGrid {
            if owner === paneGroup {
                _ = try? await client.run("refresh-client -C \(want.cols)x\(want.rows)")
            }
            await refreshSnapshot()
            target = model.snapshot?.pane(pane.paneID) ?? pane
        }

        // A generation swap may have happened during the awaits above — a retired group stops here,
        // and must never rebuild an old window's screen into a live sink. **Check both layers**: the group itself may
        // already have been replaced by `retireGroup`, and the controller may also have been replaced inside the group.
        guard paneGroups[pane.windowID] === owner,
              owner.controller(for: pane.paneID) === controller else { return }

        // A known residual window (I2, unfixed): between the moment S when the snapshot is taken from capture and the moment E of the `endRestore()` below,
        // if tmux pushes another `%output` for this pane,
        // it is neither in the snapshot nor kept past the feedOpen gate. The boundary, and why it cannot be changed to
        // "buffer during the rebuild and replay at endRestore", see the analysis of the same name left over from Phase 2.
        if let sink = controller.sink {
            try? await PaneStateRestorer.restore(pane: target, into: sink, using: client)
        }
        controller.endRestore()
        onPaneRestored?(pane.paneID)
    }

    /// **The M8 sweep has been deleted** (Phase 4a). One sentence is left here so the next person does not think it was missed.
    ///
    /// It originally sent `-A off` to all invisible panes in the same session, to realize §13
    /// "pay only for what is visible". The T0 measurement judged it mutually exclusive with the activity badge: once the stream is closed tmux
    /// does not read the pty and cannot know whether that pane produced output (with a positive control — the same script
    /// differing by one line that closes the stream, `activity` goes from 1 to 0).
    ///
    /// **The cost, do not forget**:
    /// - The acceptance criterion of §52 "20 sessions / 100 panes, visible ≤ 10 streaming, the rest
    ///   on the `-A off` path CPU ≈ 0" **no longer holds**. Phase 5 has to measure again.
    /// - A flood from background panes now competes with visible panes for the same control connection. Gate 3 currently
    ///   floods only visible panes and does not cover this new scenario.
    ///
    /// Restoring the power savings means giving up the tab badge — the two cannot both be had; this is a measured conclusion, not a preference between trade-offs.
    static let sweepIsGone = true
}

// MARK: - The "arrow keys become ^[[A" hint

extension IMuxSession {
    /// The foreground program echoed the keys back verbatim: find out who it is (argv is used to tell `ssh -N` apart) and show the hint.
    /// A libproc pass over the process table goes on a background thread; on return first check the connection generation, and drop old results from after a disconnect and reconnect.
    func reportRawEcho(paneID: String) {
        guard let pane = model.snapshot?.pane(paneID) else { return }
        let command = pane.currentCommand
        let shellPID = pane.panePID
        let epoch = connectionEpoch
        Task { [weak self] in
            let argv = await Task.detached { RawEchoHints.foregroundArgv(command: command, shellPID: shellPID) }.value
            guard let self, self.connectionEpoch == epoch else { return }
            self.rawEcho.show(RawEchoHint(paneID: paneID, command: command, argv: argv))
        }
    }

    /// The banner's "End it (Ctrl-C)": send that pane a 0x03, the same path as the user pressing Ctrl-C themselves
    /// (`send-keys -H`, through the pipeline). After the program exits the banner disappears by itself with the snapshot.
    public func interruptForeground(_ hint: RawEchoHint) {
        enqueue(TmuxInput.rawCommand([0x03], pane: hint.paneID))
        rawEcho.clear()
    }
}
