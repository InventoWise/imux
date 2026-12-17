import Darwin
import Foundation

/// One pane's process state right now. `foreground` = the name of the first process of the terminal's foreground process group (same definition as tmux's
/// `pane_current_command`: tmux also takes the tty's foreground process group); `descendants` has the same definition as
/// `PaneProcesses.descendantNames` (level order, same level by pid, excluding the shell itself).
struct PaneProcessState: Equatable, Sendable {
    let foreground: String
    let descendants: [String]
}

/// Kernel-pushed process events (kqueue `EVFILT_PROC`), so sidebar icons catch up about 30ms after the foreground program changes.
///
/// Why it is needed: the tmux format subscription (`PaneStatusSubscription`) compares only once per second, and `CommandObserver`'s
/// process table scan runs every 10 seconds; the kernel does not notify tmux when the foreground program changes, so tmux can only poll.
/// This directly watches fork / exec / exit / signal of each pane's shell and all its descendants, event-driven,
/// needs no user-installed hook, and covers background sessions, ssh and script wrappers (`sh -c 'node …'`).
///
/// Measured (2026-10-16, macOS 26.6.2, probe in the shared note kqueue-pane-process-spike.md):
/// - without coalescing, fork → detection takes 1–2ms; but with 20 of 100 panes running `ls; sleep 0.3` that is 383 events per second, CPU 5.9%;
/// - coalescing 30ms per pane: CPU 1.9%, foreground changes drop from 11030 per 30s to 36 (a few-millisecond short command is swallowed,
///   the icon does not flicker), detection about 30–35ms; coalescing 100ms saves no more CPU, just slower.
///
/// Not observable: tmux options (`@imux_exit`), that is the format subscription's job; processes of other users (root
/// processes started by sudo) are unverified, and a watch failure only falls back to the subscription's 1 second.
///
/// All state is read and written only on `queue`; callbacks are also emitted from `queue`, and the caller hops to the MainActor itself.
final class PaneProcessWatcher: @unchecked Sendable {
    static let coalesce: DispatchTimeInterval = .milliseconds(30)

    private let queue = DispatchQueue(label: "imux.pane-process-watcher")
    private let onChange: @Sendable (_ paneID: String, _ state: PaneProcessState) -> Void

    private var shellOfPane: [String: pid_t] = [:]
    private var sources: [pid_t: DispatchSourceProcess] = [:]
    private var paneOfPID: [pid_t: String] = [:]
    private var last: [String: PaneProcessState] = [:]
    private var pending: Set<String> = []
    private var retries: [String: Int] = [:]
    private var stopped = false

    init(onChange: @escaping @Sendable (_ paneID: String, _ state: PaneProcessState) -> Void) {
        self.onChange = onChange
    }

    /// Switch to this set of panes (pane id → shell pid, from the snapshot). Attach the new ones, detach the vanished ones,
    /// then **recompute everything once**: besides job control there can be foreground switches that cannot be observed, so reconcile every time the snapshot changes.
    func sync(_ panes: [String: pid_t]) {
        queue.async { [self] in
            guard !stopped else { return }
            for (pane, shell) in shellOfPane where panes[pane] != shell {
                unwatchPane(pane)
            }
            for (pane, shell) in panes where shellOfPane[pane] != shell {
                shellOfPane[pane] = shell
                watchTree(shell, pane: pane)
            }
            for pane in panes.keys { schedule(pane) }
        }
    }

    /// Detach all watches. Events that arrive afterward and recomputes already queued are void.
    func stop() {
        queue.sync {
            stopped = true
            for source in sources.values { source.cancel() }
            sources = [:]; paneOfPID = [:]; shellOfPane = [:]; last = [:]; pending = []; retries = [:]
        }
    }

    /// For tests: wait for the work already queued on the queue (including one coalescing window) to finish.
    func flush() async {
        await withCheckedContinuation { cont in
            queue.asyncAfter(deadline: .now() + Self.coalesce + .milliseconds(5)) { cont.resume() }
        }
    }

    // MARK: - On the queue

    private func unwatchPane(_ pane: String) {
        for (pid, owner) in paneOfPID where owner == pane {
            sources.removeValue(forKey: pid)?.cancel()
            paneOfPID[pid] = nil
        }
        shellOfPane[pane] = nil
        last[pane] = nil
        retries[pane] = nil
    }

    /// Register first, then read: the other way round, an exec landing between "reading child processes" and "registering" would be missed.
    /// macOS does not support `NOTE_TRACK`, so a child can only attach itself in its parent's fork event.
    private func watchTree(_ pid: pid_t, pane: String) {
        watch(pid, pane: pane)
        for child in Self.children(of: pid) { watchTree(child, pane: pane) }
    }

    private func watch(_ pid: pid_t, pane: String) {
        guard sources[pid] == nil else { return }
        // `.signal`: Ctrl-Z / `fg` / `bg` only change the foreground process group, with no fork, exec or exit.
        let source = DispatchSource.makeProcessSource(
            identifier: pid, eventMask: [.fork, .exec, .exit, .signal], queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source, !self.stopped else { return }
            let mask = source.data
            if mask.contains(.exit) {
                source.cancel()
                self.sources[pid] = nil
                self.paneOfPID[pid] = nil
            }
            if mask.contains(.fork) { self.watchTree(pid, pane: pane) }
            self.schedule(pane)
        }
        sources[pid] = source
        paneOfPID[pid] = pane
        source.resume()
    }

    /// One coalescing window per pane: events within the window trigger only one recompute at the end.
    private func schedule(_ pane: String) {
        guard pending.insert(pane).inserted else { return }
        queue.asyncAfter(deadline: .now() + Self.coalesce) { [weak self] in
            guard let self, !self.stopped else { return }
            self.pending.remove(pane)
            self.recompute(pane)
        }
    }

    private func recompute(_ pane: String) {
        guard let shell = shellOfPane[pane] else { return }
        let pgid = Self.foregroundGroup(of: shell)
        guard pgid > 0 else { return }   // shell is gone: wait for the snapshot to detach the pane
        let name = Self.name(of: pgid)
        // The foreground group's first process has exited but the shell has not yet taken the terminal back (measured about 20ms after exit): wait another window.
        // Wait only three times: in a pipeline `a | b` when a exits first, the foreground group's first process is absent throughout while the group is still alive.
        // Then report an empty name, and `PaneProcesses.command(of:fallback:)` falls back to tmux's version.
        if name.isEmpty, retries[pane, default: 0] < 3 {
            retries[pane, default: 0] += 1
            schedule(pane)
            return
        }
        retries[pane] = nil
        let state = PaneProcessState(foreground: name, descendants: Self.descendantNames(of: shell))
        guard state != last[pane] else { return }
        last[pane] = state
        onChange(pane, state)
    }

    // MARK: - libproc (pure reads, stateless)

    private static func bsdInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    private static func foregroundGroup(of shell: pid_t) -> pid_t {
        bsdInfo(shell).map { pid_t(bitPattern: $0.e_tpgid) } ?? 0
    }

    /// Same definition as `LibprocProcessProbe`: long name first (`pbi_name`), and `pbi_comm` if empty.
    private static func name(of pid: pid_t) -> String {
        guard var info = bsdInfo(pid) else { return "" }
        let long = withUnsafeBytes(of: &info.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if !long.isEmpty { return long }
        return withUnsafeBytes(of: &info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func children(of pid: pid_t) -> [pid_t] {
        var buffer = [pid_t](repeating: 0, count: 256)
        let count = buffer.withUnsafeMutableBytes {
            proc_listchildpids(pid, $0.baseAddress, Int32($0.count))
        }
        // The return value is a count (measured 2026-10-16).
        return count > 0 ? Array(buffer.prefix(Int(count))).sorted() : []
    }

    private static func descendantNames(of shell: pid_t) -> [String] {
        var names: [String] = []
        var level = [shell]
        var seen: Set<pid_t> = [shell]
        while !level.isEmpty {
            let next = level.flatMap(children(of:)).filter { seen.insert($0).inserted }.sorted()
            names += next.map(name(of:)).filter { !$0.isEmpty }
            level = next
        }
        return names
    }
}
