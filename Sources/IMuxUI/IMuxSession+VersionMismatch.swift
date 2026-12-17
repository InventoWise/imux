import Foundation
import TmuxCore

/// The two ways out of the version-mismatch page (design doc §59.2): continue with the tmux that matches the server, or restart the server after user confirmation.
///
/// The tmux processes here all run **without a control connection** (this page is only reached when the connection could not be established), so they do not go through the pipe
/// but through the time-bounded `BoundedSubprocess`: the same kind of one-shot process as `firstSessionName` and `TmuxBootstrap`.
/// `kill-server` is sent only after the user clicks "Restart server" in the confirmation dialog.
extension IMuxSession {
    /// When the client and server versions really differ, set the state to `.versionMismatch` and return true.
    ///
    /// - Parameter serverVersion: nil = the current tmux cannot talk to the server, so it cannot be asked.
    /// - Returns: false = same version (or the client version cannot be read, so nothing to compare); the caller reports the generic connection failure as usual.
    @discardableResult
    func reportVersionMismatch(tmuxPath: String, serverVersion: String?, serverPID: pid_t?,
                               epoch: Int) async -> Bool {
        let clientVersion: String?
        if let tmuxInstall, tmuxInstall.path == tmuxPath {
            clientVersion = tmuxInstall.version
        } else {
            clientVersion = await TmuxDiscovery.readVersionOffMainThread(at: tmuxPath)
        }
        if serverVersion != nil, clientVersion == nil || clientVersion == serverVersion { return false }
        let initial = TmuxVersionMismatch(clientPath: tmuxPath, clientVersion: clientVersion,
                                          serverVersion: serverVersion, matchingTmux: nil)
        let socket = socketName
        let completed = await Self.offMainThread {
            MatchingTmuxFinder.live(socketName: socket)
                .complete(initial, candidates: MatchingTmuxFinder.liveCandidates(serverPID: serverPID))
        }
        guard connectionEpoch == epoch else { return true }
        model.setStatus(.versionMismatch(completed))
        return true
    }

    /// "Continue with the tmux matching the server": use it for this run, then reconnect.
    public func useTmux(_ path: String, version: String?) async {
        chosenTmuxPath = path
        tmuxInstall = version.map { TmuxInstall(path: path, version: $0) }
        await reconnect()
    }

    /// Before restarting, list the sessions and programs that will be ended. nil = cannot be asked (the server is gone or cannot be talked to); the caller re-detects directly.
    func serverRestartPlan(tool: String) async -> ServerRestartPlan? {
        let epoch = connectionEpoch
        guard let reply = try? await BoundedSubprocess.runOffMainThread(
            tool, ["-L", socketName, "list-panes", "-a", "-F", ServerRestartPlan.format],
            timeout: .seconds(5)),
            reply.status == 0, connectionEpoch == epoch, client == nil
        else { return nil }
        return ServerRestartPlan.parse(reply.stdout, tool: tool)
    }

    /// After user confirmation: `kill-server`, then re-detect. The server started afterward is the newly found tmux,
    /// so the previously chosen old version is void (`chosenTmuxPath` is cleared).
    func restartServer(_ plan: ServerRestartPlan) async {
        let epoch = connectionEpoch
        guard client == nil else { return }
        saveBackupNow?()
        serverRestartRequested = true
        _ = try? await BoundedSubprocess.runOffMainThread(
            plan.tool, ["-L", socketName, "kill-server"], timeout: .seconds(5))
        guard connectionEpoch == epoch else { return }
        chosenTmuxPath = nil
        tmuxInstall = nil
        await reconnect()
    }

    /// Move the blocking probe to a separate thread (same reason as `BoundedSubprocess.captureOffMainThread`).
    private static func offMainThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            Thread { continuation.resume(returning: work()) }.start()
        }
    }

    // MARK: - Restart while connected ("About iMux", owner decision, 2026-10-22)

    /// The restart list for the server row in "About iMux": only offered while connected (when not connected, the version-mismatch page path above applies).
    func connectedServerRestartPlan() -> ServerRestartPlan? {
        guard isConnected, let snapshot = model.snapshot else { return nil }
        // `tool` is used only by the not-connected path to send kill-server; while connected, kill-server goes through the pipe, so this just records the source.
        return ServerRestartPlan.from(snapshot, tool: tmuxInstall?.path ?? "tmux")
    }

    /// After the user clicks "Restart server" in the confirmation dialog. Same outcome as `restartServer`, different path:
    /// - connected, so `kill-server` goes through the pipe ("commands only go through the pipe"), with no separate one-shot process;
    /// - **does not wait for a reply** (the server is the one that is meant to exit). Once the server exits, the control connection receives `%exit`,
    ///   `noteControlClientExit` writes the state as "disconnected"; on "connected → disconnected" the coordinator reconnects automatically once,
    ///   the reconnect finds the tmux on disk (the new version), no sessions → `autoRestore`,
    ///   and `serverRestartRequested` makes it restore the commands too.
    func restartServerWhileConnected() {
        guard isConnected else { return }
        saveBackupNow?()
        serverRestartRequested = true
        // The old version chosen earlier on the version-mismatch page is void: the reconnect must find the one on disk.
        chosenTmuxPath = nil
        enqueue("kill-server")
    }
}
