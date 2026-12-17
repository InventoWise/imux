import CommandBook
import Darwin
import Foundation
import Observation
import TmuxCore

/// Contents of the pane option `@imux_hook`: the hook version loaded by this pane's shell, and the pid that can receive the reload signal (USR1).
/// Written only from hook version 2; older hooks and shells that did not load the hook are both nil.
struct PaneHookTag: Equatable, Sendable {
    let revision: Int
    /// 0 = the user handles USR1 themselves, the hook did not take it over, and no signal may be sent.
    let reloadPID: Int32

    init(revision: Int, reloadPID: Int32) {
        self.revision = revision
        self.reloadPID = reloadPID
    }

    init?(_ raw: String) {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let revision = Int(parts[0]), let pid = Int32(parts[1]), pid >= 0 else { return nil }
        self.init(revision: revision, reloadPID: pid)
    }
}

struct ShellHookReloadSummary: Equatable, Sendable {
    /// Signal sent or typed on its behalf.
    var applied = 0
    /// A program is running; follow up after the prompt returns.
    var waiting = 0

    /// Number of panes the plan has to handle (excluding those already on the current version and other shells).
    static func pending(_ plan: [String: ShellHookReloader.Action]) -> Int {
        plan.values.filter { $0 != .current && $0 != .skipOtherShell }.count
    }
}

/// After replacing the hook file, make shells that are **already open** use the new hook too (restarting iMux does not help: the shell lives in the tmux server).
///
/// One approach per pane (`action`, a pure function):
/// - Already the current version: leave alone.
/// - Hook with USR1 reload (version 2 onward): send the signal, the shell re-sources by itself. When idle it takes effect immediately, when a command is running it waits until the command ends;
///   nothing appears on screen (measured zsh 5.9, bash 3.2, 2026-10-16).
/// - Older hook / no hook loaded, shell idle at the prompt: first press Ctrl-C to clear the current line, then type ` source <hook file>` on its behalf.
///   Ctrl-C becomes SIGINT via the terminal driver, independent of editing key bindings: zsh emacs / vi bindings, bash `set -o vi`, an unclosed quote's
///   continuation line (PS2) were all measured correct. The cost is that unsubmitted input is cleared. **zsh's push-line (`M-q`) is not used to keep the draft**:
///   when `$EDITOR` / `$VISUAL` contains `vi`, zsh defaults to vi bindings, and `M-q` becomes "enter command mode + unbound key",
///   the following ` s` is taken as a vi command, and a line of garbage was measured executing (`echo` followed by a mangled `source …`); the key bindings cannot be looked up from outside.
/// - A program is running (vim, ssh, a service): do not disturb, wait for the foreground to return to the shell (`PaneProcesses`, noticed in about 35ms) and then type.
///   A foreground that is a **shell running a script** (a `#!/bin/zsh` script, `zsh -c ...`) also counts as running: the process name is likewise `zsh`,
///   and going by name alone would send Ctrl-C to the script and interrupt it directly (measured 2026-12-13: a pane started with a `#!/bin/zsh -f` script,
///   and the script died of SIGINT as soon as iMux connected). The distinction relies on the argv of the first process of the foreground process group (`runsScript`).
/// - Another shell (the hook file serves only one kind of shell): skip.
@MainActor
final class ShellHookReloader {
    enum Action: Equatable {
        case current
        case signal(pid: Int32)
        case keys
        case waitIdle
        case skipOtherShell
    }

    nonisolated static let shellNames: Set<String> = ["zsh", "bash", "sh", "fish", "ksh", "tcsh", "csh", "dash", "nu", "xonsh"]

    /// What to do for a pane. `foreground` is the foreground process name (may carry a login shell's leading `-`); nil = not known yet.
    /// `foregroundArgv` is the argv of the first process of the foreground process group; nil = unreadable, judge by name (old behavior).
    /// `processName` looks up the pid's current process name, to confirm the signal is not sent to a pid that has changed hands.
    nonisolated static func action(tag: PaneHookTag?, foreground: String?, shell: ShellIntegrationShell,
                                   foregroundArgv: [String]? = nil,
                                   revision: Int = ShellIntegrationShell.hookRevision,
                                   processName: (Int32) -> String?) -> Action {
        if let tag, tag.revision >= revision { return .current }
        if let tag, tag.revision >= 2, tag.reloadPID > 0,
           processName(tag.reloadPID).map(normalized) == shell.rawValue {
            return .signal(pid: tag.reloadPID)
        }
        guard let foreground = foreground.map(normalized), !foreground.isEmpty else { return .waitIdle }
        if foreground == shell.rawValue {
            return foregroundArgv.map(runsScript) == true ? .waitIdle : .keys
        }
        return shellNames.contains(foreground) ? .skipOtherShell : .waitIdle
    }

    /// This shell's argv is running a script / command string, rather than waiting for input at the prompt. Pure function.
    ///
    /// The argv of an interactive shell has only options: `-zsh` (login), `zsh`, `zsh -l`, `/bin/zsh -il`, `bash --login`.
    /// One running a script carries an operand (`/bin/zsh -f /path/run.sh`, measured with `ps -o args` on 2026-12-13),
    /// a command string carries `-c` (possibly merged into an option cluster, such as `-lc`). The argument of `-o name` / `-O name` is not an operand.
    /// Anything after `--` = a script. Anything unrecognized counts as "running": better to reload later than to interrupt the user's program.
    nonisolated static func runsScript(_ argv: [String]) -> Bool {
        var rest = argv.dropFirst()[...]
        while let arg = rest.popFirst() {
            if arg == "--" || arg == "-" { return !rest.isEmpty }
            if arg.hasPrefix("--") { continue }
            guard let flag = arg.first, flag == "-" || flag == "+", arg.count > 1 else { return true }
            let cluster = arg.dropFirst()
            if cluster.contains("c") { return true }
            if let last = cluster.last, last == "o" || last == "O" { _ = rest.popFirst() }
        }
        return false
    }

    nonisolated static func normalized(_ name: String) -> String {
        name.hasPrefix("-") ? String(name.dropFirst()) : name
    }

    /// From this version on, zsh's USR1 handling redraws the prompt while editing the command line and fills in A / B.
    nonisolated static let redrawRevision = 3

    /// The screen restored after switching window has no OSC 133 marks, and click-to-position the cursor has to wait for the next prompt;
    /// a zsh idle at the prompt redraws immediately on receiving USR1 (measured zsh 5.9). Returns the pid to signal, nil = do not signal.
    /// bash does not: while readline waits for input bash defers the trap until after Return, so it cannot redraw.
    nonisolated static func redrawPID(tag: PaneHookTag?, foreground: String?,
                                      processName: (Int32) -> String?) -> Int32? {
        guard let tag, tag.revision >= redrawRevision, tag.reloadPID > 0,
              foreground.map(normalized) == "zsh",
              processName(tag.reloadPID).map(normalized) == "zsh" else { return nil }
        return tag.reloadPID
    }

    /// Keys typed on its behalf (tmux commands, entering the pipe in order). Text uses `-H`: characters in the path need not go through tmux's quoting rules.
    /// `hookFile` is the path as written in the shell (`~/...` or an absolute path). Leading space: with HIST_IGNORE_SPACE /
    /// HISTCONTROL=ignorespace set it does not enter history.
    nonisolated static func keyCommands(pane: String, hookFile: String) -> [String] {
        let line = " source \(hookFile)"
        return ["send-keys -t \(pane) C-c",
                "send-keys -t \(pane) -H \(TmuxEscaping.hexBytes(line).joined(separator: " "))",
                "send-keys -t \(pane) Enter"]
    }

    private let session: IMuxSession
    private let processes: PaneProcesses?
    private let processName: @Sendable (Int32) -> String?
    /// The pane's first-process pid -> the argv of the first process of the foreground process group of its terminal.
    private let foregroundArgv: @Sendable (Int32) -> [String]?
    private let sendSignal: @Sendable (Int32) -> Void
    struct Waiting: Equatable {
        let shell: ShellIntegrationShell
        let hookFile: String
    }
    /// Panes waiting to return to the prompt.
    private(set) var waiting: [String: Waiting] = [:]
    private var tracking = false

    init(session: IMuxSession, processes: PaneProcesses?,
         processName: @escaping @Sendable (Int32) -> String? = ShellHookReloader.liveProcessName,
         foregroundArgv: @escaping @Sendable (Int32) -> [String]? = ShellHookReloader.liveForegroundArgv,
         sendSignal: @escaping @Sendable (Int32) -> Void = { _ = kill($0, SIGUSR1) }) {
        self.session = session
        self.processes = processes
        self.processName = processName
        self.foregroundArgv = foregroundArgv
        self.sendSignal = sendSignal
    }

    /// Each pane's `@imux_hook`. nil = no connection or the query failed.
    func tags() async -> [String: PaneHookTag?]? {
        // Space separated: neither the pane id nor `version:pid` contains a space (tmux does not interpret `\t` inside single quotes).
        guard let response = await session.runDirect("list-panes -a -F '#{pane_id} #{@imux_hook}'"),
              !response.isError else { return nil }
        var result: [String: PaneHookTag?] = [:]
        for line in response.lines {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard let pane = parts.first, pane.hasPrefix("%") else { continue }
            result[String(pane)] = parts.count > 1 ? PaneHookTag(String(parts[1])) : nil
        }
        return result
    }

    /// A pane has just finished restoring its screen: an idle zsh is asked to redraw the prompt (with A / B).
    func redrawPrompt(pane: String) async {
        guard let response = await session.runDirect("display -p -t \(pane) '#{@imux_hook}'"),
              !response.isError else { return }
        let tag = PaneHookTag(response.text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let pid = Self.redrawPID(tag: tag, foreground: foreground(of: pane), processName: processName)
        else { return }
        sendSignal(pid)
    }

    /// What to do for each pane.
    func plan(shell: ShellIntegrationShell) async -> [String: Action]? {
        guard let tags = await tags() else { return nil }
        var plan: [String: Action] = [:]
        for (pane, tag) in tags {
            plan[pane] = Self.action(tag: tag, foreground: foreground(of: pane), shell: shell,
                                     foregroundArgv: argv(of: pane), processName: processName)
        }
        return plan
    }

    /// Execute per the plan. Waiting panes are followed up automatically when they return to the prompt.
    @discardableResult
    func apply(_ plan: [String: Action], shell: ShellIntegrationShell, hookFile: String) -> ShellHookReloadSummary {
        var summary = ShellHookReloadSummary()
        for (pane, action) in plan.sorted(by: { $0.key < $1.key }) {
            switch action {
            case .current, .skipOtherShell: break
            case .signal(let pid):
                sendSignal(pid)
                summary.applied += 1
            case .keys:
                type(pane: pane, hookFile: hookFile)
                summary.applied += 1
            case .waitIdle:
                waiting[pane] = Waiting(shell: shell, hookFile: hookFile)
                summary.waiting += 1
            }
        }
        if !waiting.isEmpty { track() }
        return summary
    }

    func stop() { waiting = [:] }

    private func type(pane: String, hookFile: String) {
        for command in Self.keyCommands(pane: pane, hookFile: hookFile) { session.enqueue(command) }
    }

    private func argv(of pane: String) -> [String]? {
        guard let pid = session.model.snapshot?.panes.first(where: { $0.paneID == pane })?.panePID,
              pid > 0 else { return nil }
        return foregroundArgv(pid)
    }

    private func foreground(of pane: String) -> String? {
        let fallback = session.model.snapshot?.panes.first { $0.paneID == pane }?.currentCommand
        return processes?.command(of: pane, fallback: fallback) ?? fallback
    }

    /// Look at the waiting panes whenever the foreground process or the snapshot changes.
    private func track() {
        guard !tracking else { return }
        tracking = true
        check()
    }

    private func check() {
        guard !waiting.isEmpty else { tracking = false; return }
        let alive = withObservationTracking { () -> Set<String> in
            _ = processes?.foregroundByPane
            // A script zsh finishes and returns to an interactive zsh: the foreground name did not change (both are zsh), what changed is the descendant processes.
            _ = processes?.namesByPane
            return Set(session.model.snapshot?.panes.map(\.paneID) ?? [])
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.check() }
        }
        for (pane, entry) in waiting {
            guard alive.contains(pane) else { waiting[pane] = nil; continue }
            guard let name = foreground(of: pane).map(Self.normalized), !name.isEmpty else { continue }
            if name == entry.shell.rawValue {
                if argv(of: pane).map(Self.runsScript) == true { continue }
                waiting[pane] = nil
                type(pane: pane, hookFile: entry.hookFile)
            } else if Self.shellNames.contains(name) {
                waiting[pane] = nil
            }
        }
    }

    /// The argv of the first process of the foreground process group (`KERN_PROCARGS2`; `/bin/zsh` of the same user is readable too, measured 2026-12-13).
    nonisolated static func liveForegroundArgv(_ panePID: Int32) -> [String]? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(panePID, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let leader = pid_t(bitPattern: info.e_tpgid)
        guard leader > 0 else { return nil }
        return LibprocProcessProbe().details(pid: leader)?.argv
    }

    nonisolated static func liveProcessName(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXCOMLEN) * 2 + 1)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }
}
