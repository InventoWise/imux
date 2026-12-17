import CommandBook
import Foundation
import PortForensics
import TmuxCore

/// Starting from zero sessions (spec §7.4). When the server does not exist after boot, iMux stays at `noSessions`:
/// it can only create sessions through the control connection, and the control connection must first attach to an existing session.
///
/// Approach: when there is no control connection, run a one-off `new-session -d` separately, then go through the existing `reconnect()`.
/// This is the same approach as `firstSessionName` running `list-sessions` in `connect()` (a one-off
/// tmux process before the connection is established), and is **not** an exception to "commands go through the pipe only": that invariant guards against ordering races between two paths on the same connection,
/// and before the connection is established there is no such race.
///
/// Another approach was also measured to work: use control mode to run `new-session -A -s <name> -c <cwd>` directly, creating and connecting in one step.
/// It was not chosen because it would change `TmuxControlClient`'s launch arguments and `connect()`, the most sensitive part of the repo.
///
/// **The environment that spawns the server must be supplemented with UTF-8.** An iMux process launched from the Dock has no `LANG` / `LC_*` at all
/// (measured 2026-09-17); the server spawned here passes its own environment to all later panes, and without the supplement every pane
/// runs under the C locale, garbling CJK file names and input. The supplement follows `TmuxLocale.utf8Hardened`: it touches only
/// `LC_CTYPE`, with the smallest blast radius.
enum TmuxBootstrap {
    static let timeout: Duration = .seconds(10)

    /// argv form, not through a shell, so no shell quoting is needed; but the values of `-s`, `-c`, `-n` are expanded as formats
    /// (measured), so `formatEscape` is still required.
    /// When `windowName` is nil `-n` is not passed, leaving it to tmux's automatic-rename (shows the foreground command).
    static func arguments(socketName: String, sessionName: String?, cwd: String,
                          windowName: String?) -> [String] {
        var arguments = ["-L", socketName, "new-session", "-d", "-P", "-F", "#{session_name}"]
        if let sessionName { arguments += ["-s", TmuxInput.formatEscape(sessionName)] }
        arguments += ["-c", TmuxInput.formatEscape(cwd)]
        if let windowName { arguments += ["-n", TmuxInput.formatEscape(windowName)] }
        return arguments
    }

    static func environment(from base: [String: String]) -> [String: String] {
        TmuxLocale.utf8Hardened(base)
    }
}

extension IMuxSession {
    /// "New session" in the terminal area at zero sessions (§53 Case 0). This screen used to only tell the user to go type
    /// `tmux new` in a terminal, while what starting needs (UTF-8 environment, time limit, generation guard) was already here.
    /// Start a shell in the home directory, leave the name to tmux's default numbering, then reconnect.
    /// `cwd`: the directory of the first session (Finder "Open in iMux"); default home directory.
    public func createFirstSession(cwd: String = NSHomeDirectory()) async {
        guard client == nil else { return }
        let epoch = connectionEpoch
        var discovered = pinnedTmuxPath
        if discovered == nil { discovered = try? await TmuxDiscovery.findOffMainThread().path }
        guard let tmuxPath = discovered else {
            model.setStatus(.tmuxUnavailable(.detect(.notFound)))
            return
        }
        // Check again before spawning a process (CLAUDE.md invariant).
        guard connectionEpoch == epoch, client == nil else { return }
        let runner = SystemProcessRunner(
            environment: TmuxBootstrap.environment(from: ProcessInfo.processInfo.environment))
        let result = await runner.run(
            tmuxPath, TmuxBootstrap.arguments(socketName: socketName, sessionName: nil,
                                              cwd: cwd, windowName: nil),
            timeout: TmuxBootstrap.timeout)
        guard result.exitCode == 0, !result.timedOut else {
            let reason = result.timedOut
                ? L10n.tr("didn't finish within 10 seconds", comment: "Bootstrap failure reason")
                : result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            model.setStatus(.failed(L10n.tr("Couldn't create a session: \(reason)", comment: "Bootstrap failure")))
            return
        }
        await reconnect()
    }

    /// With no session, bootstrap first and then launch (spec §7.4). When already connected go straight to `launch`.
    /// The first entry is used to create the session; the remaining entries from external sources go into the same session.
    public func bootstrapAndLaunch(_ items: [LaunchItem]) async -> [UUID: LaunchOutcome] {
        if client != nil { return await launch(items) }
        var outcomes: [UUID: LaunchOutcome] = [:]
        let valid = items.filter { item in
            guard Self.isDirectory(item.cwd) else {
                outcomes[item.entryID] = .failed(L10n.tr("Folder not found: \(item.cwd)", comment: "Launch failure"))
                return false
            }
            return true
        }
        guard let first = valid.first else { return outcomes }
        let epoch = connectionEpoch
        // The probe moves off the main thread (reason in `TmuxDiscovery.findOffMainThread`); generation changes during suspension
        // are blocked by the "check again before spawning a process" below.
        var discovered = pinnedTmuxPath
        if discovered == nil { discovered = try? await TmuxDiscovery.findOffMainThread().path }
        guard let tmuxPath = discovered else {
            for item in valid { outcomes[item.entryID] = .failed(L10n.tr("tmux not found", comment: "Launch failure")) }
            return outcomes
        }
        // Check again before spawning a process (CLAUDE.md invariant): during this time it may already have been connected via another path.
        guard connectionEpoch == epoch, client == nil else {
            return outcomes.merging(await launch(valid)) { current, _ in current }
        }
        let runner = SystemProcessRunner(
            environment: TmuxBootstrap.environment(from: ProcessInfo.processInfo.environment))
        let result = await runner.run(
            tmuxPath, TmuxBootstrap.arguments(socketName: socketName,
                                              sessionName: first.session ?? LaunchPlanner.sessionName(for: first.windowName),
                                              cwd: Self.sessionStart(first), windowName: first.windowName),
            timeout: TmuxBootstrap.timeout)
        guard result.exitCode == 0, !result.timedOut,
              let created = result.stdout.split(separator: "\n").first.map(String.init) else {
            let reason = result.timedOut
                ? L10n.tr("didn't finish within 10 seconds", comment: "Bootstrap failure reason")
                : result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            for item in valid { outcomes[item.entryID] = .failed(L10n.tr("Couldn't create a session: \(reason)", comment: "Bootstrap failure")) }
            return outcomes
        }
        await reconnect()
        guard client != nil, let pane = firstPane(ofSession: created) else {
            for item in valid { outcomes[item.entryID] = .failed(L10n.tr("Created session \(created), but couldn't connect", comment: "Launch failure")) }
            return outcomes
        }
        if Self.sessionStart(first) != first.cwd { await moveShell(pane.paneID, to: first.cwd) }
        if !first.command.isEmpty { typeCommand(first.command, into: pane.paneID) }
        outcomes[first.entryID] = .launched(windowID: pane.windowID)
        let rest = await launch(Array(valid.dropFirst()))
        return outcomes.merging(rest) { current, _ in current }
    }

    private func firstPane(ofSession name: String) -> PlacedPane? {
        guard let snapshot = model.snapshot,
              let session = snapshot.sessions.first(where: { $0.name == name }) else { return nil }
        guard let window = snapshot.windows.filter({ $0.sessionID == session.sessionID })
                .min(by: { $0.index < $1.index }),
              let pane = snapshot.panes.filter({ $0.windowID == window.windowID })
                .min(by: { $0.index < $1.index }) else { return nil }
        return PlacedPane(windowID: window.windowID, paneID: pane.paneID, sessionName: name)
    }
}
