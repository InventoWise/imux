import Foundation

/// Identity of one run. pids get reused, so it must be compared together with the start time.
/// The start time is truncated to whole seconds, so it stays strictly equal after an ISO 8601 round trip.
public struct RunIdentity: Codable, Hashable, Sendable {
    public let pid: Int32
    public let startedAt: Date
    public init(pid: Int32, startedAt: Date) { self.pid = pid; self.startedAt = startedAt }
    public init(pid: Int32, startedAtSeconds: Int64) {
        self.init(pid: pid, startedAt: Date(timeIntervalSince1970: TimeInterval(startedAtSeconds)))
    }
}

public enum CandidateLocation: Equatable, Sendable {
    /// In a pane of a connected server; the value is that pane's shell pid (commands started in nested shells and subshells are attributed to it too).
    case pane(shellPID: Int32)
    /// In an external terminal; nil when the label can't be obtained (e.g. the ancestor chain passes through a root process).
    case external(terminal: String?)
    /// The ancestors include a tmux server but it can't be attributed now: either not connected yet, or a new pane of the connected server
    /// not yet in the snapshot. Such a run is neither added nor treated as stopped this round (spec §4.1).
    case unattributed
}

/// A candidate: one job spawned directly by an interactive shell (a single command or a whole pipeline).
public struct Candidate: Equatable, Sendable {
    /// argv of each member, sorted by start time; a single command has one element.
    public let members: [[String]]
    /// PATH of the group leader, used when reconstructing the command (spec §4.3).
    public let path: String?
    public let cwd: String?
    /// Process group leader, i.e. the first pipeline member.
    public let run: RunIdentity
    /// Direct parent shell. Stop classification needs to know whether it is still alive (spec §6.4).
    public let shell: RunIdentity
    public let location: CandidateLocation
}

public enum CandidateSelector {
    /// Adds dash, tcsh, ksh on top of `WindowCloseGuard.shells`.
    public static let shellNames: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "tcsh", "ksh"]

    /// First process name up the parent chain that is neither a shell nor `login` → terminal name shown in the UI. Display only.
    static let terminalLabels: [(prefix: String, label: String)] = [
        ("wavesrv", "Wave"), ("iTermServer", "iTerm2"), ("iTerm2", "iTerm2"),
        ("Terminal", "Terminal"), ("ghostty", "Ghostty"),
        ("Cursor Helper", "Cursor"), ("Code Helper", "VS Code"),
    ]

    /// All arguments are options and there is no `-c`: this is the argv shape of an interactive shell (a login shell is `-zsh`, a single element).
    public static func isInteractiveShellArgv(_ argv: [String]) -> Bool {
        argv.dropFirst().allSatisfy { $0.hasPrefix("-") && $0 != "-c" }
    }

    public static func terminalLabel(forProcessName name: String) -> String? {
        terminalLabels.first { name.hasPrefix($0.prefix) }?.label
    }

    /// spec §4.1: a process whose parent is an interactive shell (shell name, has a controlling terminal, argv all options) is a candidate;
    /// candidates under the same parent shell and the same process group merge into one.
    ///
    /// - Parameter connectedPaneShellPIDs: pane shell pids of the connected server; nil means not connected.
    public static func select(summaries: [ProcessSummary], details: (Int32) -> ProcessDetails?,
                              uid: UInt32, connectedPaneShellPIDs: Set<Int32>?) -> [Candidate] {
        let byPID = Dictionary(summaries.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var cache: [Int32: ProcessDetails?] = [:]
        func detailsOf(_ pid: Int32) -> ProcessDetails? {
            if let cached = cache[pid] { return cached }
            let found = details(pid)
            cache[pid] = found
            return found
        }
        func isInteractiveShell(_ process: ProcessSummary) -> Bool {
            guard shellNames.contains(process.name), process.hasTTY,
                  let argv = detailsOf(process.pid)?.argv else { return false }
            return isInteractiveShellArgv(argv)
        }
        // The pane shell's parent is the connected server; no need to ask tmux again.
        let ourServers = Set((connectedPaneShellPIDs ?? []).compactMap { byPID[$0]?.ppid })

        var groups: [String: [ProcessSummary]] = [:]
        for process in summaries where process.uid == uid && process.hasTTY {
            guard let parent = byPID[process.ppid], isInteractiveShell(parent) else { continue }
            if isInteractiveShell(process) { continue }   // a nested interactive shell is not itself a command
            groups["\(process.ppid):\(process.pgid)", default: []].append(process)
        }
        return groups.values.compactMap { members -> Candidate? in
            let sorted = members.sorted { ($0.startedAt, $0.pid) < ($1.startedAt, $1.pid) }
            let leader = sorted.first { $0.pid == $0.pgid } ?? sorted[0]
            guard let parent = byPID[leader.ppid],
                  let location = locate(from: parent, byPID: byPID, panes: connectedPaneShellPIDs,
                                        ourServers: ourServers),
                  let leaderDetails = detailsOf(leader.pid) else { return nil }
            let argvs = sorted.compactMap { detailsOf($0.pid)?.argv }
            guard argvs.count == sorted.count else { return nil }   // a member's command line is unreadable: skip this round
            return Candidate(
                members: argvs, path: leaderDetails.path, cwd: leaderDetails.cwd,
                run: RunIdentity(pid: leader.pid, startedAtSeconds: leader.startedAt),
                shell: RunIdentity(pid: parent.pid, startedAtSeconds: parent.startedAt),
                location: location)
        }
        .sorted { $0.run.pid < $1.run.pid }
    }

    /// Walks up the ancestors from the parent shell. Returns nil to discard (this process is under another tmux server).
    static func locate(from parentShell: ProcessSummary, byPID: [Int32: ProcessSummary],
                       panes: Set<Int32>?, ourServers: Set<Int32>) -> CandidateLocation? {
        var current: ProcessSummary? = parentShell
        var terminal: String?
        var labelled = false
        while let process = current, process.pid > 1 {
            if let panes, panes.contains(process.pid) { return .pane(shellPID: process.pid) }
            if process.name == "tmux" {
                // Without a connection we can't tell whether this is our server, so freeze it rather than drop it.
                guard panes != nil else { return .unattributed }
                return ourServers.contains(process.pid) ? .unattributed : nil
            }
            if !labelled, !shellNames.contains(process.name), process.name != "login" {
                labelled = true
                terminal = terminalLabel(forProcessName: process.name)
            }
            current = byPID[process.ppid]
        }
        return .external(terminal: terminal)
    }
}
