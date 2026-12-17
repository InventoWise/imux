import Foundation

/// Probe orchestration. The order, timeouts and degradation of the four external commands are all here; parsing is entirely delegated to
/// the pure functions of Task 2.
public struct PortInspector: Sendable {
    /// Time limit per command. lsof/ps/netstat all read kernel tables locally, 2 seconds is enough;
    /// docker gets 2 seconds separately because the CLI hangs when the daemon isn't running.
    private static let probeTimeout: Duration = .seconds(2)

    private let runner: any ProcessRunner

    public init(runner: any ProcessRunner) {
        self.runner = runner
    }

    /// The two shapes of a probe call that "didn't run at all", folded into the same "don't know" exit.
    ///
    /// - `timedOut`: it ran but didn't finish.
    /// - `exitCode < 0`: **it never started** — `SystemProcessRunner` returns `exitCode: -1` when `process.run()`
    ///   throws (executable missing, no execute permission). This used
    ///   to go unchecked: when both probes failed to start, it went all the way to `pids.isEmpty → .free`,
    ///   and the panel then said "nobody is listening on this port right now" — yet another case of turning "don't know" into "none".
    ///
    /// **The criterion is `< 0` rather than `!= 0`**: lsof exits normally with 1 when it finds no listener,
    /// netstat may also exit non-zero, that is "asked, none", and must be kept apart from "couldn't find out";
    /// negative values are only produced by this repo's own runner on launch failure and never collide with real exit codes.
    ///
    /// `stderr` is carried into the reason as is: this is the only place in the repo that consumes it, and when a probe didn't start,
    /// that `NSError` line ("No such file or directory") is the only clue the user has for self-diagnosis.
    private static func launchFailure(_ r: RunResult, _ name: String) -> ProbeOutcome? {
        if r.timedOut { return .probeUnavailable(reason: L10n.tr("\(name) timed out", comment: "Probe failure")) }
        guard r.exitCode < 0 else { return nil }
        let detail = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return .probeUnavailable(reason: detail.isEmpty
                                 ? L10n.tr("\(name) couldn't start", comment: "Probe failure")
                                 : L10n.tr("\(name) couldn't start: \(detail)", comment: "Probe failure"))
    }

    public func inspect(port: Int) async -> ProbeOutcome {
        let lsof = await runner.run("/usr/sbin/lsof",
                                    ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-FpcnuLR"],
                                    timeout: Self.probeTimeout)
        if let failure = Self.launchFailure(lsof, "lsof") { return failure }

        let listeners = LsofOutput.parse(lsof.stdout)
        if !listeners.isEmpty { return .listeners(listeners) }

        // lsof coming back empty-handed is **exactly** the "port belongs to another user" path,
        // and also exactly the path where "can't find out" must least be taken as "not occupied".
        let netstat = await runner.run("/usr/sbin/netstat", ["-anv", "-p", "tcp"],
                                       timeout: Self.probeTimeout)
        if let failure = Self.launchFailure(netstat, "netstat") { return failure }

        switch NetstatOutput.listeners(onPort: port, in: netstat.stdout) {
        case .unparseable(let why):
            return .probeUnavailable(reason: "netstat \(why)")
        case .listeners(let pids):
            return pids.isEmpty ? .free : .invisible(pids: pids)
        }
    }
    /// Full listening list (spec 2026-10-16-imux-port-view-design §3.5): the same lsof, without the port filter.
    /// Empty output (lsof exits 1) = nothing listening, the same criterion as a single port; only a timeout / failure to start counts as not found.
    public func listAll() async -> PortListingOutcome {
        let lsof = await runner.run("/usr/sbin/lsof", Self.listAllArguments, timeout: Self.probeTimeout)
        if case .probeUnavailable(let reason) = Self.launchFailure(lsof, "lsof") {
            return .probeUnavailable(reason: reason)
        }
        return .listeners(LsofOutput.parse(lsof.stdout))
    }

    /// The port view's title bar shows this command (with the `-F` meant for the parser removed).
    public static let listAllArguments = ["-nP", "-iTCP", "-sTCP:LISTEN", "-FpcnuLR"]
    public static let listAllDisplayCommand = "lsof -nP -iTCP -sTCP:LISTEN"

    /// Process tree snapshot.
    ///
    /// - Returns: `nil` = **the probe itself didn't succeed** (timeout / failed to start), not "there are no processes on this
    ///   machine". This used to return `[:]`, merging the two, with the deterministic consequence of a wrong statement:
    ///   `[:]` → `ProcessTree.chain` returns `[]` → `PortAttributor` falls to
    ///   `.unattributed` → the panel announces "not under any pane (may have daemonized)", while
    ///   the command line and parent chain rows are both empty. Callers must tell the two apart themselves; never fall back `nil` to `[:]` again.
    public func processTree() async -> [Int32: ProcessFacts]? {
        let ps = await runner.run("/bin/ps", ["-axo", "pid=,ppid=,user=,command="],
                                  timeout: Self.probeTimeout)
        guard !ps.timedOut, ps.exitCode >= 0 else { return nil }
        return ProcessTree.parse(ps.stdout)
    }

    /// The start time is **returned as is, not parsed into a Date**: it is only for display, and the format of `lstart`
    /// varies with the locale; parsing it would only introduce a failure point nobody needs.
    public func startedAt(pid: Int32) async -> String? {
        let r = await runner.run("/bin/ps", ["-o", "lstart=", "-p", "\(pid)"],
                                 timeout: Self.probeTimeout)
        guard !r.timedOut else { return nil }
        let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    /// The process's working directory (the "Directory" row of the port view detail): `lsof -a -p PID -d cwd -Fn`.
    /// nil if unobtainable (timeout, someone else's process, process already exited), and the UI then doesn't show the row — display only.
    public func cwd(pid: Int32) async -> String? {
        let r = await runner.run("/usr/sbin/lsof", ["-a", "-p", "\(pid)", "-d", "cwd", "-Fn"],
                                 timeout: Self.probeTimeout)
        guard !r.timedOut, r.exitCode == 0 else { return nil }
        return LsofOutput.cwd(r.stdout)
    }

    /// Call contract: this only answers "does `docker ps` report a
    /// container bound to this port", and does **not** answer "is this port occupied by Docker" — the caller should first
    /// recognize a docker proxy process in the listener list (`DockerOutput.isDockerProxy`),
    /// and then decide whether to ask here; this can't give the judgment "not occupied by Docker".
    public func docker(port: Int) async -> DockerLookup {
        let r = await runner.run(DockerOutput.resolvedExecutablePath(),
                                 ["ps", "--filter", "publish=\(port)",
                                  "--format", "{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Ports}}"],
                                 timeout: Self.probeTimeout)
        if r.timedOut { return .dockerButUnreachable(reason: L10n.tr("docker didn't respond (the daemon may not be running)", comment: "Probe failure")) }
        if r.exitCode != 0 { return .dockerButUnreachable(reason: L10n.tr("The docker command is unavailable", comment: "Probe failure")) }
        // exitCode == 0 with no output line is a definite negative
        // answer from the docker daemon — "asked, none", not "couldn't find out". Translating it to dockerButUnreachable
        // would assert to the user something this code actually doesn't know ("Docker is forwarding this port");
        // that is the mirror violation of this feature's discipline: turning "know" into "don't know",
        // the opposite direction of "turning a timeout into free", but equally a wrong statement.
        guard let first = DockerOutput.parse(r.stdout).first else { return .notDocker }
        return .container(first)
    }
}
