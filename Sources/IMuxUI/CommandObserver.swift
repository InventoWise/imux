import CommandBook
import Foundation
import TmuxCore

/// A pane's name in tmux. Record the name, not the id: `$N` / `@N` are not stable after a server restart.
struct PaneLabel: Sendable, Equatable {
    let session: String
    let window: String
}

/// The command book's observer (spec §4): scans the process table every 10 seconds and merges the observations into the store.
///
/// **Does not pause when the window is covered or minimized**, the opposite of `PortPanelPresence`: the port panel need not poll when nobody is looking,
/// while the observer's value is precisely that it keeps recording when the user is not looking. Measured cost is 0.68 ms per round.
/// On teardown `stop()` must be called to cancel explicitly (the repo has had a lesson of a background load turning into an orphan, idling for 10 hours).
///
/// Sends no tmux command and does not go through the command pipeline; it only reads `AppModel.snapshot` to get the pane_pid mapping.
/// It holds just one lifecycle: the scan task.
@MainActor
public final class CommandObserver {
    public static let interval: Duration = .seconds(10)

    private let probe: any ProcessProbe
    private let store: CommandBookStore
    private let model: AppModel
    private let uid: UInt32
    private let now: () -> Date
    private let bootTime: () -> Date?
    private var loop: Task<Void, Never>?
    /// The accelerator layer of kernel process events (`PaneProcessWatcher`). Follows `start` / `stop`.
    private var watcher: PaneProcessWatcher?
    private var classifiedStartup = false
    /// The pane process tree produced as a by-product (used to classify sidebar icons). The same process table, no extra scan.
    let paneProcesses: PaneProcesses
    /// Called after one scan round has been merged (auto backup updates with the new running state, see `CommandBookCoordinator+AutoBackup`).
    var afterScan: (() -> Void)?

    public init(probe: any ProcessProbe = LibprocProcessProbe(), store: CommandBookStore, model: AppModel,
                uid: UInt32 = getuid(), now: @escaping () -> Date = Date.init,
                bootTime: @escaping () -> Date? = BootTime.current,
                paneProcesses: PaneProcesses = PaneProcesses()) {
        self.probe = probe; self.store = store; self.model = model
        self.uid = uid; self.now = now; self.bootTime = bootTime
        self.paneProcesses = paneProcesses
    }

    public func start() {
        guard loop == nil else { return }
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.scanOnce()
                try? await Task.sleep(for: CommandObserver.interval)
            }
        }
        startWatcher()
    }

    public func stop() {
        loop?.cancel()
        loop = nil
        watcher?.stop()
        watcher = nil
    }

    /// Start the kernel event listener and make it follow the snapshot (pane additions / removals and a server swap on reconnect all show in the snapshot).
    /// internal: tests want only this real-time layer, not the 10-second scan (the scan also writes `namesByPane`, which would hide who wrote it).
    func startWatcher() {
        guard watcher == nil else { return }
        let processes = paneProcesses
        let watcher = PaneProcessWatcher { pane, state in
            Task { @MainActor [weak processes] in processes?.apply(paneID: pane, state) }
        }
        self.watcher = watcher
        trackSnapshot(watcher)
    }

    /// `withObservationTracking` reports only once, so re-register after each report. Stop if the watcher was replaced (stop was called).
    private func trackSnapshot(_ watcher: PaneProcessWatcher) {
        guard self.watcher === watcher else { return }
        let panes = withObservationTracking {
            Self.paneIDsByShell(model)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.trackSnapshot(watcher) }
        }
        var byPane: [String: Int32] = [:]
        for (shell, pane) in panes { byPane[pane] = shell }
        paneProcesses.retain(panes: Set(byPane.keys))
        watcher.sync(byPane)
    }

    /// Scan one round. Tests call it directly, without relying on the timer.
    public func scanOnce() async {
        let panes = Self.paneLabels(model)
        let paneShells = panes.map { Set($0.keys) }
        let paneIDs = Self.paneIDsByShell(model)
        let probe = self.probe
        let uid = self.uid
        // Probing is a synchronous system call (about 1 ms); do it off the main thread, and merge back onto the main thread.
        let result = await Task.detached {
            () -> (candidates: [Candidate], alive: Set<RunIdentity>, trees: [String: [String]],
                   memory: [String: PaneMemory])? in
            guard let summaries = try? probe.summaries() else { return nil }
            let candidates = CandidateSelector.select(summaries: summaries, details: probe.details(pid:),
                                                      uid: uid, connectedPaneShellPIDs: paneShells)
            let alive = Set(summaries.map { RunIdentity(pid: $0.pid, startedAtSeconds: $0.startedAt) })
            var trees: [String: [String]] = [:]
            var memory: [String: PaneMemory] = [:]
            for (shell, paneID) in paneIDs {
                trees[paneID] = PaneProcesses.descendantNames(ofShell: shell, in: summaries)
                // The same process table also gives the footprint (spec 2026-10-16-imux-memory-design §3.1).
                memory[paneID] = PaneMemory.of(shell: shell, in: summaries, footprint: probe.footprint(pid:))
            }
            return (candidates, alive, trees, memory)
        }.value
        // Cannot read the process table: this round is void. "Cannot read" must not be taken as "everything stopped".
        guard let result else { return }
        paneProcesses.update(result.trees)
        let now = now()
        paneProcesses.updateMemory(result.memory, now: now)
        if !classifiedStartup {
            classifiedStartup = true
            let boot = bootTime()
            store.update {
                $0 = ObservationLedger.classifyOnStartup(isAlive: result.alive.contains, bootTime: boot,
                                                         now: now, $0)
            }
        }
        let observations = result.candidates.compactMap { Self.observation(from: $0, panes: panes) }
        store.update {
            $0 = ObservationLedger.applyScan(observations, isAlive: result.alive.contains, now: now, to: $0)
        }
        afterScan?()
    }

    /// Candidate → observation: restore, pass the built-in rules, redact (spec §4.1 item 5).
    nonisolated static func observation(from candidate: Candidate, panes: [Int32: PaneLabel]?) -> ScanObservation? {
        let origin: EntryOrigin
        switch candidate.location {
        case .pane(let shellPID):
            guard let label = panes?[shellPID] else { return nil }
            origin = .tmux(session: label.session, window: label.window)
        case .external(let terminal):
            origin = .external(terminal: terminal)
        case .unattributed:
            // Alive but cannot be attributed: do not add. Existing runs are kept by isAlive and are not treated as stopped.
            return nil
        }
        guard let cwd = candidate.cwd else { return nil }
        let normalized = candidate.members.map { CommandNormalizer.normalize($0, path: candidate.path) }
        guard let first = normalized.first, !AdmissionPolicy.isBuiltinExcluded(first) else { return nil }
        let redacted = normalized.map(SecretRedactor.redact)
        return ScanObservation(
            key: ObservedKey(command: CommandNormalizer.commandLine(redacted.map(\.argv)), cwd: cwd),
            needsCompletion: redacted.contains { $0.redacted }, origin: origin,
            run: candidate.run, shell: candidate.shell)
    }

    /// pane shell pid → pane id (used to classify sidebar icons). Empty when not connected.
    static func paneIDsByShell(_ model: AppModel) -> [Int32: String] {
        guard case .connected = model.status, let snapshot = model.snapshot else { return [:] }
        return Dictionary(snapshot.panes.map { ($0.panePID, $0.paneID) }, uniquingKeysWith: { first, _ in first })
    }

    /// Gives the pane mapping only when connected with a snapshot; otherwise returns nil, and candidates under tmux all cannot be attributed.
    /// The snapshot uses `list-panes -a`, which covers the panes of all sessions.
    static func paneLabels(_ model: AppModel) -> [Int32: PaneLabel]? {
        guard case .connected = model.status, let snapshot = model.snapshot else { return nil }
        let sessions = Dictionary(snapshot.sessions.map { ($0.sessionID, $0.name) },
                                  uniquingKeysWith: { first, _ in first })
        let windows = Dictionary(snapshot.windows.map { ($0.windowID, $0.name) },
                                 uniquingKeysWith: { first, _ in first })
        var labels: [Int32: PaneLabel] = [:]
        for pane in snapshot.panes {
            guard let session = sessions[pane.sessionID], let window = windows[pane.windowID] else { continue }
            labels[pane.panePID] = PaneLabel(session: session, window: window)
        }
        return labels
    }
}
