import CommandBook
import Foundation

// Path bar "Reclaim memory": controlled per-process restart (spec 2026-10-16-imux-memory-design.md §3.6).
//
// A process only returns all its memory to the system when it exits, so all iMux can do is stop it and rerun the original command.
// Ctrl-C does not always stop it (REPLs, editors and AI assistants intercept it, ssh drops on one press), so categories decide what can be restarted;
// reruns do not rely on shell history (under SHARE_HISTORY, ↑ may fetch another pane's command) but on the command recorded in the command book.

/// Reclaim plan for one pane. A pure value; the menu and the confirmation dialog take their text from it.
struct ReclaimPlan: Identifiable, Equatable {
    let paneID: String
    /// Foreground program name (`node`).
    let name: String
    let category: ProcessCategory
    /// Current total usage of the non-shell processes.
    let current: UInt64
    /// Total usage when the same set of processes was first seen.
    let baseline: UInt64
    /// Baselines are always seen within 60 seconds of process start, so we can say "at startup".
    let baselineNearStart: Bool
    /// Command and directory to rerun; nil = stop only (the command book has no entry, or the command was redacted).
    let command: String?
    let cwd: String?
    /// Why it can only stop (shown in the confirmation dialog).
    let stopOnlyReason: String?
    /// Usage the same command had when it last just started (a launch iMux saw first-hand). Used for estimates when the baseline is not the startup value.
    var learnedStartup: UInt64? = nil

    var id: String { paneID }
    var restarts: Bool { command != nil }

    /// What the program will use again after a restart: first-hand startup baseline > learned startup usage of the same command > unknown.
    ///
    /// A baseline first seen after iMux opened must not be used: the process ran for 17 hours and iMux had only been open 2 minutes,
    /// so "now − baseline" is just those 2 minutes of growth (user screenshot, 2026-10: a 2.8GB node showed "reclaim ~4MB").
    var startupEstimate: UInt64? {
        if baselineNearStart { return baseline }
        return learnedStartup
    }

    /// When the startup usage is unknown, the reclaimable amount can only be an upper bound (= everything now).
    var isUpperBound: Bool { restarts && startupEstimate == nil }

    /// A restart only reclaims the growth; stop-only releases everything; with unknown startup usage, give the upper bound.
    var reclaimable: UInt64 {
        guard restarts, let startup = startupEstimate else { return current }
        return current > startup ? current - startup : 0
    }

    /// Categories that are safe to restart with Ctrl-C (the table in spec §3.6). Others do not appear in the menu.
    static let restartable: Set<ProcessCategory> = [.devServer, .monitor, .tunnel, .container]

    /// Under 1MB counts as "very little".
    static let negligible: UInt64 = 1 << 20

    static func make(paneID: String, name: String, category: ProcessCategory, memory: PaneMemory,
                     baselines: [ProcessKey: MemoryBaseline],
                     entry: (command: String, cwd: String, needsCompletion: Bool)?) -> ReclaimPlan? {
        guard restartable.contains(category) else { return nil }
        let program = memory.program
        let current = program.reduce(0) { $0 + $1.bytes }
        // A process without a baseline (just appeared, not scanned yet) is computed from its current value: never overstate the reclaimable amount.
        let baseline = program.reduce(0) { $0 + (baselines[$1.key]?.bytes ?? $1.bytes) }
        let nearStart = program.allSatisfy { baselines[$0.key]?.nearStart ?? false }
        let reason = rerunBlocker(entry.map { $0.needsCompletion })
        let runnable = reason == nil ? entry : nil
        return ReclaimPlan(paneID: paneID, name: name, category: category, current: current, baseline: baseline,
                           baselineNearStart: nearStart, command: runnable?.command, cwd: runnable?.cwd,
                           stopOnlyReason: reason)
    }

    /// Why the command cannot be rerun from the command book (shared by Reclaim memory and the port view's "Restart"). Parameter: nil = the command book has no entry; otherwise it is `needsCompletion`.
    static func rerunBlocker(_ needsCompletion: Bool?) -> String? {
        switch needsCompletion {
        case nil: L10n.tr("The command book has not recorded this command yet (it ran for under 30 seconds), so it can't be rerun", comment: "Reason a command can't be rerun")
        case true?: L10n.tr("The command contains a redacted secret, so it can't be rerun automatically", comment: "Reason a command can't be rerun")
        case false?: nil
        }
    }

    // MARK: - Text

    var menuTitle: String {
        let current = SessionMemory.format(current), reclaimable = SessionMemory.format(self.reclaimable)
        guard restarts else { return L10n.tr("Stop \(name), freeing \(current) (won't rerun)…", comment: "Memory menu item") }
        if isUpperBound { return L10n.tr("Restart \(name), reclaiming up to \(reclaimable)…", comment: "Memory menu item") }
        if self.reclaimable < Self.negligible { return L10n.tr("Restart \(name) (reclaims very little)…", comment: "Memory menu item") }
        return L10n.tr("Restart \(name), reclaiming about \(reclaimable)…", comment: "Memory menu item")
    }

    var title: String {
        restarts ? L10n.tr("Restart \(name) to reclaim memory?", comment: "Reclaim sheet title")
            : L10n.tr("Stop \(name)?", comment: "Reclaim sheet title")
    }

    var benefit: String {
        let now = SessionMemory.format(current)
        guard restarts else { return L10n.tr("Using \(now) now; all of it is freed when stopped.", comment: "Reclaim benefit") }
        guard let startup = startupEstimate.map(SessionMemory.format) else {
            return L10n.tr("Using \(now) now. It started before iMux began watching, so its startup usage is unknown: restarting frees at most \(now), and it takes some back once it starts again. After one restart, iMux remembers its startup usage and gives an accurate estimate next time.", comment: "Reclaim benefit")
        }
        let gain = SessionMemory.format(reclaimable)
        switch (baselineNearStart, reclaimable < Self.negligible) {
        case (true, false):
            return L10n.tr("Using \(now) now, about \(startup) at startup; about \(gain) can be reclaimed. Usage grows again as it runs.", comment: "Reclaim benefit")
        case (true, true):
            return L10n.tr("Using \(now) now, about \(startup) at startup; very little can be reclaimed. Usage grows again as it runs.", comment: "Reclaim benefit")
        case (false, false):
            return L10n.tr("Using \(now) now, about \(startup) after its last start; about \(gain) can be reclaimed. Usage grows again as it runs.", comment: "Reclaim benefit")
        case (false, true):
            return L10n.tr("Using \(now) now, about \(startup) after its last start; very little can be reclaimed. Usage grows again as it runs.", comment: "Reclaim benefit")
        }
    }

    var risks: [String] {
        var risks: [String] = switch category {
        case .monitor: [L10n.tr("Log following pauses for a few seconds", comment: "Reclaim risk")]
        case .container: [L10n.tr("The container stops and starts again; the service is unavailable meanwhile", comment: "Reclaim risk")]
        default: [L10n.tr("Requests in progress are interrupted; the service stops for a few seconds and the port is briefly unavailable", comment: "Reclaim risk")]
        }
        let lower = name.lowercased()
        if lower.contains("ngrok") { risks.append(L10n.tr("The public address may change (ngrok's free plan gets a new URL on every restart)", comment: "Reclaim risk")) }
        if lower.contains("cloudflared") { risks.append(L10n.tr("The tunnel disconnects and reconnects", comment: "Reclaim risk")) }
        if let stopOnlyReason { risks.append(L10n.tr("It won't rerun after stopping: \(stopOnlyReason)", comment: "Reclaim risk")) }
        return risks
    }

    /// Learned startup usage is keyed by "directory + command".
    var startupKey: String? {
        guard let command, let cwd else { return nil }
        return URL(fileURLWithPath: cwd).standardized.path + "\u{0}" + command
    }

    /// Text to type into the pane. If the directory equals the pane's current directory, type it directly; otherwise prefix `cd`.
    func typedText(currentPath: String?) -> String? {
        guard let command, let cwd else { return nil }
        return Self.typedText(command: command, cwd: cwd, currentPath: currentPath)
    }

    static func typedText(command: String, cwd: String, currentPath: String?) -> String {
        let same = currentPath.map { URL(fileURLWithPath: $0).standardized.path }
            == URL(fileURLWithPath: cwd).standardized.path
        return same ? command : "cd \(FileCommands.quote(cwd)) && \(command)"
    }

    /// "Press Ctrl-C in %3, then run in ~/api: npm run dev".
    var steps: String {
        guard let command, let cwd else { return L10n.tr("Press Ctrl-C in \(paneID).", comment: "Reclaim steps") }
        let dir = cwd.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        return L10n.tr("Press Ctrl-C in \(paneID), then run in \(dir): \(command)", comment: "Reclaim steps")
    }
}

extension CommandBookCoordinator {
    /// Upper bound for waiting for the program to stop, and the polling interval (spec §3.6 execution step 3).
    static let reclaimStopTimeout: Duration = .seconds(5)
    static let reclaimPollInterval: Duration = .milliseconds(100)

    /// Reclaimable panes in this session, largest reclaimable amount first.
    func reclaimPlans(sessionID: String) -> [ReclaimPlan] {
        guard let snapshot = session.model.snapshot else { return [] }
        let processes = paneProcesses
        return snapshot.panes.filter { $0.sessionID == sessionID }.compactMap { pane in
            guard let memory = processes.memoryByPane[pane.paneID] else { return nil }
            let command = processes.command(of: pane.paneID, fallback: pane.currentCommand)
            // When the foreground is an idle shell, whatever is running can only be a background job (`&`): Ctrl-C goes only to the foreground process group and cannot stop it.
            guard ProcessCategory.classify(command: command) != .idleShell else { return nil }
            let category = ProcessCategory.classify(command: command, descendants: processes.names(of: pane.paneID))
            let run = store.document.running.runs.first { $0.shell.pid == pane.panePID && $0.lostAt == nil }
            let entry = run.flatMap { store.document.entry(id: $0.entryID) }
            var plan = ReclaimPlan.make(
                paneID: pane.paneID, name: command ?? pane.currentCommand, category: category, memory: memory,
                baselines: processes.baselines,
                entry: entry.map { ($0.command, $0.cwd, $0.needsCompletion) })
            if let key = plan?.startupKey {
                // Saw it start first-hand: record the usage of this command just after start, so the next time iMux opens late it can still estimate.
                if plan?.baselineNearStart == true, let baseline = plan?.baseline { startupFootprints[key] = baseline }
                plan?.learnedStartup = startupFootprints[key]
            }
            return plan
        }
        .sorted { $0.reclaimable > $1.reclaimable }
    }

    /// Execute: Ctrl-C → wait to return to an idle shell (up to 5 seconds) → rerun the original command → report the result after the next scan.
    /// If it cannot be stopped, show a hint and do not rerun; never send SIGKILL automatically.
    func reclaim(_ plan: ReclaimPlan, reportAfter: Duration = CommandObserver.interval + .seconds(2)) async {
        let model = session.model
        let typed = plan.typedText(currentPath: model.snapshot?.pane(plan.paneID)?.currentPath)
        guard await stopPane(plan.paneID) else {
            model.setNotice(L10n.tr("\(plan.name) did not stop. Click Reclaim again to send another Ctrl-C, or end it in the terminal.", comment: "Reclaim result"))
            return
        }
        if let typed { session.typeCommand(typed, into: plan.paneID) }
        // Report after the next scan (one scan per 10 seconds), so the numbers are post-restart.
        try? await Task.sleep(for: reportAfter)
        let after = paneProcesses.memoryByPane[plan.paneID]?.program.reduce(0) { $0 + $1.bytes }
        let before = SessionMemory.format(plan.current)
        // The value from the scan after the restart is this command's usage just after start: remember it for the next estimate.
        if plan.restarts, let key = plan.startupKey, let after, after > 0 { startupFootprints[key] = after }
        if plan.restarts {
            model.setNotice(L10n.tr("\(plan.name): \(before) → \(after.map(SessionMemory.format) ?? "—") (grows again as it runs)", comment: "Reclaim result"))
        } else {
            model.setNotice(L10n.tr("Stopped \(plan.name), freeing about \(before)", comment: "Reclaim result"))
        }
    }

    /// Controlled stop: send Ctrl-C to the pane and wait to return to an idle shell (up to 5 seconds). Shared by Reclaim memory and the port view's "Stop / Restart".
    /// Returns false if it cannot be stopped, for the caller to say so; never escalates to SIGKILL automatically.
    func stopPane(_ paneID: String) async -> Bool {
        session.enqueue("send-keys -t \(paneID) C-c")
        return await waitUntilIdle(paneID)
    }

    private func waitUntilIdle(_ paneID: String) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + Self.reclaimStopTimeout
        while clock.now < deadline {
            try? await Task.sleep(for: Self.reclaimPollInterval)
            let pane = session.model.snapshot?.pane(paneID)
            let command = paneProcesses.command(of: paneID, fallback: pane?.currentCommand)
            if ProcessCategory.classify(command: command, descendants: paneProcesses.names(of: paneID)) == .idleShell {
                return true
            }
        }
        return false
    }
}
