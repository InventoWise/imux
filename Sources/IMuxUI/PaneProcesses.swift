import CommandBook
import Foundation
import Observation

/// Which processes are still running under each pane's shell (process names, in level order). Used for sidebar icon classification.
///
/// **Why it is needed**: tmux's `#{pane_current_command}` reports only the foreground process name. When the foreground is a script
/// (`bash ./acme/run-all.sh` starting two `cloudflared tunnel`s, measured 2026-10-16), tmux reports `bash`
/// and the icon becomes "idle shell". What is really running is only visible in the process tree.
///
/// Two sources, both hung on the command book's collector (`CommandObserver`), sending no tmux commands:
/// - the libproc full-table scan every 10 seconds (already running anyway), overwriting `namesByPane` wholesale;
/// - kernel process events from `PaneProcessWatcher`, writing `namesByPane` and `foregroundByPane` per pane, catching up in about 30ms.
/// Both compute the same thing, last write wins. Only present when `main.swift` injected a `CommandBookCoordinator`;
/// without it the sidebar keeps looking only at tmux's foreground process name.
@MainActor
@Observable
public final class PaneProcesses {
    /// pane id → names of the descendant processes of that pane's shell (excluding the shell itself), level-order traversal, same level by pid.
    public private(set) var namesByPane: [String: [String]] = [:]

    /// pane id → foreground process name (computed live from kernel events, same definition as `pane_current_command`).
    public private(set) var foregroundByPane: [String: String] = [:]

    /// pane id → memory usage of that pane's process tree (including the shell). Only the 10-second scan writes it
    /// (spec 2026-10-16-imux-memory-design §3.1).
    private(set) var memoryByPane: [String: PaneMemory] = [:]

    public init() {}

    /// A session's total (all its panes added up). nil when no pane has data.
    func sessionMemory(paneIDs: [String]) -> SessionMemory? {
        SessionMemory.of(panes: paneIDs.compactMap { memoryByPane[$0] })
    }

    /// Usage of each process when first seen (spec §3.6). Only the reclaim plan reads it; it does not trigger UI refresh.
    @ObservationIgnored private(set) var baselines: [ProcessKey: MemoryBaseline] = [:]

    func updateMemory(_ next: [String: PaneMemory], now: Date = Date()) {
        baselines = MemoryBaseline.update(baselines, with: next.values.flatMap(\.processes), now: now)
        // Same reason as `update`: if unchanged, do not make the sidebar and path bar recompute.
        guard next != memoryByPane else { return }
        memoryByPane = next
    }

    func names(of paneID: String) -> [String] { namesByPane[paneID] ?? [] }

    /// Known for certain that no processes are under this pane's shell. Not yet scanned (a new pane) counts as unknown and returns false.
    func hasNoDescendants(_ paneID: String) -> Bool { namesByPane[paneID]?.isEmpty == true }

    /// Foreground command for icon classification: use the live value if there is one, otherwise fall back to `pane_current_command` in the tmux snapshot
    /// (the snapshot catches up in about 1 second via the format subscription, see `PaneStatusSubscription`).
    func command(of paneID: String, fallback: String?) -> String? {
        guard let live = foregroundByPane[paneID], !live.isEmpty else { return fallback }
        return live
    }

    /// The watcher reports a pane's new state. Written only when it really changed (same reason as `update`).
    func apply(paneID: String, _ state: PaneProcessState) {
        if foregroundByPane[paneID] != state.foreground { foregroundByPane[paneID] = state.foreground }
        if namesByPane[paneID] != state.descendants { namesByPane[paneID] = state.descendants }
    }

    /// Panes no longer in the snapshot: drop their live values too, leaving no stale foreground name.
    func retain(panes: Set<String>) {
        let next = foregroundByPane.filter { panes.contains($0.key) }
        if next.count != foregroundByPane.count { foregroundByPane = next }
    }

    func update(_ next: [String: [String]]) {
        // @Observable notifies even on equal assignment (measured on Swift 6.2.4): one scan every 10 seconds, so do not make the sidebar recompute if unchanged.
        guard next != namesByPane else { return }
        namesByPane = next
    }

    /// Process names of all descendants of `shellPID` (excluding itself), level order. A pure function.
    nonisolated static func descendantNames(ofShell shellPID: Int32, in summaries: [ProcessSummary]) -> [String] {
        let children = Dictionary(grouping: summaries, by: \.ppid)
        var names: [String] = []
        var level = [shellPID]
        var seen: Set<Int32> = [shellPID]
        while !level.isEmpty {
            let next = level.flatMap { children[$0] ?? [] }
                .filter { seen.insert($0.pid).inserted }
                .sorted { $0.pid < $1.pid }
            names += next.map(\.name)
            level = next.map(\.pid)
        }
        return names
    }
}
