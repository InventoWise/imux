import Darwin
import Foundation
import TmuxCore

/// The tmux found and the running server are not the same version and cannot connect (design doc §59.2).
///
/// The symptom the design doc originally expected was `protocol version mismatch`, but measured it is not: since tmux 2.0 the protocol number has always been 8
/// (`PROTOCOL_VERSION` in the 2.0 / 2.3 / 2.4 / 2.9a / 3.3a / 3.6a sources), so that error is never hit.
/// Measured on 2026-10-18 on an isolated socket with a source-built 3.3a against Homebrew's 3.6a, two other symptoms:
/// - **Old server + new client** (the most common after upgrading tmux): `list-sessions` / `list-panes` /
///   `kill-server` all work, and `#{version}` reports the server's 3.3a; but `-CC attach-session` outputs not a single
///   character and does not exit either (in the server's `-vv` log this client's IDENTIFY_STDIN / STDOUT are -1,
///   with nowhere to write control output). On the iMux side it shows as a handshake timeout.
/// - **New server + old client**: every command gives exit code 1 + stderr `server exited unexpectedly`,
///   while the server itself stays alive. This used to fall into `.noSessions`, where "New session" fails as well.
public struct TmuxVersionMismatch: Equatable, Sendable {
    /// The tmux iMux uses this time.
    public var clientPath: String
    /// nil = unreadable (`-V` timed out).
    public var clientVersion: String?
    /// nil = this tmux cannot talk to the server, so the server's version cannot be asked (new server + old client).
    public var serverVersion: String?
    /// Another tmux with the same version as the server that can connect to it; nil = none found, "continue with it" is not offered.
    public var matchingTmux: String?

    public init(clientPath: String, clientVersion: String?, serverVersion: String?, matchingTmux: String?) {
        self.clientPath = clientPath
        self.clientVersion = clientVersion
        self.serverVersion = serverVersion
        self.matchingTmux = matchingTmux
    }

    /// Which one is used to send ordinary commands to the server (list sessions, `kill-server`). With an old server + new client ordinary commands work
    /// (see the type comment), and being able to ask the server's version shows it works; when neither works it is nil and restart is not offered.
    var serverTool: String? {
        matchingTmux ?? (serverVersion != nil ? clientPath : nil)
    }

    /// stderr says "this client cannot talk to the server". `server exited unexpectedly` is measured (see the type comment);
    /// `protocol version mismatch` comes from tmux's client.c source and appears only when the protocol numbers differ.
    static func isIncompatibleReply(_ stderr: String) -> Bool {
        stderr.contains("server exited unexpectedly") || stderr.contains("protocol version mismatch")
    }
}

/// The result of the `list-sessions` before the connection: it asks for the server's version and pid on the way, without running another process.
/// `#{version}` / `#{pid}` are expanded by the server, so they are the server's and not the client's (measured: a 3.6a client against a 3.3a server gets `3.3a`).
/// The second cell carries `#{start_time}` (the server's start time): the auto backup uses `pid:start_time` to tell whether the server has been replaced,
/// and with the pid alone a restart of the computer might collide (spec 2026-10-18-imux-runbook-auto-backup-design §3).
struct BootstrapProbe: Equatable {
    /// The first two cells are the version and `pid:start_time`, followed verbatim by `BootstrapSession.format` (the user field in the last cell).
    static let format = "#{version} #{pid}:#{start_time} " + BootstrapSession.format

    var serverVersion: String?
    var serverPID: pid_t?
    /// `pid:start_time`; with the old form (pid only) it is the pid.
    var serverIdentity: String?
    /// The session to attach; nil = none that can be attached.
    var session: String?

    static func parse(_ output: String) -> BootstrapProbe {
        var probe = BootstrapProbe()
        var rest: [Substring] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            probe.serverVersion = String(parts[0])
            probe.serverPID = pid_t(parts[1].prefix { $0 != ":" })
            probe.serverIdentity = String(parts[1])
            rest.append(parts[2])
        }
        probe.session = BootstrapSession.pick(from: rest.joined(separator: "\n"))
        return probe
    }
}

/// Find a tmux with the same version as the server. All probes are injected, so the pure logic is testable; for the production probes see `live`.
struct MatchingTmuxFinder {
    /// The version from `tmux -V`; nil = unreadable.
    var version: (String) -> String?
    /// Ask the server with this tmux: when it can talk, return the probe result; when it cannot talk / times out, nil.
    var probe: (String) -> BootstrapProbe?
    /// The real path after resolving symlinks, used to skip candidates that are the same file as the current one.
    var resolve: (String) -> String

    /// Candidates: the server process's own executable (if it is still there after an upgrade, it is the strictly matching one), the versions kept in the Homebrew Cellar
    /// (`brew upgrade` clears old versions by default, and keeps them only with `HOMEBREW_NO_INSTALL_CLEANUP`), and common install locations.
    static func candidates(serverExecutable: String?,
                           cellarVersions: (String) -> [String],
                           isExecutable: (String) -> Bool) -> [String] {
        var paths: [String] = []
        if let serverExecutable { paths.append(serverExecutable) }
        for prefix in ["/opt/homebrew", "/usr/local"] {
            let cellar = prefix + "/Cellar/tmux"
            // Newer first: for several revisions of the same version number (3.5a, 3.5a_1) either order is the same, they are all that version.
            for entry in cellarVersions(cellar).sorted(by: >) { paths.append("\(cellar)/\(entry)/bin/tmux") }
        }
        paths += ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/opt/local/bin/tmux", "/usr/bin/tmux",
                  "/run/current-system/sw/bin/tmux", NSHomeDirectory() + "/.nix-profile/bin/tmux"]
        var seen = Set<String>()
        return paths.filter { isExecutable($0) && seen.insert($0).inserted }
    }

    /// Fill in what `mismatch` can be filled in with: when the server version is known, find a candidate with the same version; when unknown (the current one cannot talk),
    /// ask the server with candidates of a different version one by one, the first one that can talk is it, and the server version is obtained from it too.
    func complete(_ mismatch: TmuxVersionMismatch, candidates: [String]) -> TmuxVersionMismatch {
        var result = mismatch
        let current = resolve(mismatch.clientPath)
        var checked = Set([current])
        for candidate in candidates {
            guard checked.insert(resolve(candidate)).inserted, let found = version(candidate) else { continue }
            if let wanted = mismatch.serverVersion {
                if found == wanted { result.matchingTmux = candidate; return result }
            } else if found != mismatch.clientVersion, let reply = probe(candidate) {
                result.matchingTmux = candidate
                result.serverVersion = reply.serverVersion ?? found
                return result
            }
        }
        return result
    }

    /// Production probe. Blocking (one `-V` per candidate, one `list-sessions` when necessary, all with time limits), runs on a separate thread.
    static func live(socketName: String) -> MatchingTmuxFinder {
        MatchingTmuxFinder(
            version: { try? TmuxDiscovery.readVersion(at: $0) },
            probe: { path in
                guard let reply = try? BoundedSubprocess.run(
                    path, ["-L", socketName, "list-sessions", "-F", BootstrapProbe.format],
                    timeout: .seconds(2)), reply.status == 0 else { return nil }
                return BootstrapProbe.parse(reply.stdout)
            },
            resolve: { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
    }

    static func liveCandidates(serverPID: pid_t?) -> [String] {
        candidates(serverExecutable: serverPID.flatMap(executablePath(of:)),
                   cellarVersions: { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] },
                   isExecutable: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    /// The process's executable path (libproc, no process spawned). After an upgrade the old file is deleted and absent, and the candidate is filtered out by `isExecutable`.
    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// What is listed for the user before restarting the server: each session that will be ended and the programs in it.
struct ServerRestartPlan: Equatable, Identifiable {
    struct Doomed: Equatable {
        let session: String
        /// The foreground programs of each pane, deduplicated, order kept.
        let commands: [String]
    }

    /// The tmux used to send `list-panes` / `kill-server` (`TmuxVersionMismatch.serverTool`).
    let tool: String
    let sessions: [Doomed]
    var id: String { tool }

    /// The user field (session name) is in the last cell, split once on the first tab (repo convention).
    static let format = "#{pane_current_command}\t#{session_name}"

    /// When connected ("About iMux" restart) take the list from the snapshot, without starting another process: the snapshot already has each pane's foreground program.
    /// The same merging as `parse`: by session (snapshot order), foreground programs deduplicated, order kept.
    static func from(_ snapshot: TmuxSnapshot, tool: String) -> ServerRestartPlan {
        ServerRestartPlan(tool: tool, sessions: snapshot.sessions.map { session in
            var commands: [String] = []
            for pane in snapshot.panes where pane.sessionID == session.sessionID {
                if !pane.currentCommand.isEmpty, !commands.contains(pane.currentCommand) { commands.append(pane.currentCommand) }
            }
            return Doomed(session: session.name, commands: commands)
        })
    }

    static func parse(_ output: String, tool: String) -> ServerRestartPlan {
        var order: [String] = []
        var commands: [String: [String]] = [:]
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let session = String(parts[1]), command = String(parts[0])
            if commands[session] == nil { order.append(session); commands[session] = [] }
            if !command.isEmpty, commands[session]?.contains(command) == false { commands[session]?.append(command) }
        }
        return ServerRestartPlan(tool: tool, sessions: order.map { Doomed(session: $0, commands: commands[$0] ?? []) })
    }
}

/// Version mismatch -> the explanation and supplement of the recovery page. Pure function, used by `RecoveryPrompt`.
struct TmuxVersionMismatchAdvice: Equatable {
    let detail: String
    let note: String

    init(_ mismatch: TmuxVersionMismatch) {
        let client = mismatch.clientVersion.map { "tmux \($0) (\(mismatch.clientPath))" } ?? mismatch.clientPath
        if let server = mismatch.serverVersion {
            detail = L10n.tr("iMux found \(client), but the tmux server that's already running is version \(server). The two can't talk to each other; this usually happens when tmux is upgraded while the server keeps running.", comment: "Version mismatch page")
        } else {
            detail = L10n.tr("iMux found \(client), but it can't talk to the tmux server that's already running. The server was most likely started by a different version of tmux.", comment: "Version mismatch page")
        }
        if mismatch.serverTool != nil {
            note = L10n.tr("Restarting the server ends every tmux session and the programs running in them. iMux asks before doing it and never does it on its own.", comment: "Version mismatch page")
        } else {
            note = L10n.tr("iMux can't reach that server to restart it. When convenient, end its sessions from the Terminal where they run (or run tmux kill-server there), then click Check Again.", comment: "Version mismatch page")
        }
    }
}
