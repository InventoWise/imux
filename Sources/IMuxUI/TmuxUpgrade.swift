import Foundation
import Observation
import TmuxCore

// The new tmux version in the Settings page "About iMux" (option B, owner decision, 2026-10-18).
//
// - Only handles Homebrew-installed tmux: other sources (MacPorts, system, self-compiled) iMux does not know how to upgrade.
// - The upgrade runs `brew upgrade tmux` inside a visible tmux session (`imux-upgrade-tmux`): the output is a real terminal,
//   and Homebrew's interaction and errors are all visible. On success the session is closed and we return to the original session; on failure it is left for the user to see.
// - An upgrade only replaces the program on disk and the running server does not change: old server + new client makes `-CC attach` hang
//   (measured in `TmuxVersionMismatch`), and iMux's next connection lands on the "version mismatch" page. That page finds in the Homebrew Cellar
//   a tmux with the same version as the server to carry on with, so here `HOMEBREW_NO_INSTALL_CLEANUP=1` is passed to keep brew from deleting the old version on the way.
// - Restarting the server is offered only when the server is older than the tmux on disk (the "About iMux" server row, owner decision, 2026-10-22), and lists first, then confirms
//   (the same confirmation dialog as the "version mismatch" page): it closes all sessions and the programs in them; afterward commands are restored together per the auto backup.

/// Homebrew's view of tmux (stdout of `brew info --json=v2 tmux`).
struct TmuxBrewStatus: Equatable, Sendable {
    var installed: String
    var latest: String
    var outdated: Bool
    var pinned: Bool

    var canUpgrade: Bool { outdated && !pinned }

    static func parse(_ data: Data) -> TmuxBrewStatus? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let formula = (root["formulae"] as? [[String: Any]])?.first,
              let latest = (formula["versions"] as? [String: Any])?["stable"] as? String,
              let installed = (formula["installed"] as? [[String: Any]])?.last?["version"] as? String
        else { return nil }
        return TmuxBrewStatus(installed: installed, latest: latest,
                              outdated: formula["outdated"] as? Bool ?? false,
                              pinned: formula["pinned"] as? Bool ?? false)
    }
}

/// The command the upgrade sends to tmux. Pure function, tests check it verbatim.
enum TmuxUpgradeCommand {
    static let sessionName = "imux-upgrade-tmux"

    /// Whether this tmux was installed by Homebrew and which `brew` it corresponds to. Only the two official prefixes are recognized.
    static func brew(forTmux path: String, isExecutable: (String) -> Bool) -> String? {
        for prefix in ["/opt/homebrew", "/usr/local"] where path.hasPrefix(prefix + "/") {
            let brew = prefix + "/bin/brew"
            if isExecutable(brew) { return brew }
        }
        return nil
    }

    /// Create the session and set `remain-on-exit` in the same command: one command list is executed to completion in one go inside the server,
    /// and the child process exit is handled only in the next event-loop turn, so even if brew fails immediately it does not take the pane away before the option is set.
    static func create(brew: String) -> String {
        let prefix = TmuxSetupAdvice.prefix(ofBrew: brew)
        let path = "\(prefix)/bin:\(prefix)/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
        let shell = "echo '$ brew upgrade tmux'; '\(brew)' upgrade tmux"
        return "new-session -d -s \(sessionName) -e \"PATH=\(path)\" -e HOMEBREW_NO_INSTALL_CLEANUP=1"
            + " -e HOMEBREW_NO_ENV_HINTS=1 \"\(TmuxInput.shellEscape(shell))\""
            + " ; set-option -p -t =\(sessionName): remain-on-exit on"
    }

    static let poll = "display-message -p -t =\(sessionName): '#{pane_dead} #{pane_dead_status}'"

    /// The reply of `poll` -> nil = still running; otherwise the exit code.
    static func exitStatus(_ reply: String) -> Int32? {
        let parts = reply.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard parts.first == "1" else { return nil }
        return parts.count > 1 ? Int32(parts[1]) ?? -1 : -1
    }
}

@MainActor
@Observable
public final class TmuxUpgrade {
    public enum State: Equatable {
        case idle
        case running
        case succeeded(version: String)
        case failed(exitCode: Int32)
    }

    private(set) var state: State = .idle
    private(set) var brewStatus: TmuxBrewStatus?
    /// The version of the tmux on disk (changes after an upgrade).
    private(set) var clientVersion: String?
    /// The version of the running server (`#{version}` is expanded by the server).
    private(set) var serverVersion: String?

    @ObservationIgnored private let session: IMuxSession
    /// The `brew` used for the upgrade; nil = this tmux was not installed by Homebrew. Tests inject a fake, so as not to really upgrade.
    @ObservationIgnored private let locateBrew: @MainActor () -> String?
    /// After the upgrade starts and after the server restart is confirmed: the coordinator closes the Settings page so the user sees the main area (the upgrade session / the recovery process).
    @ObservationIgnored var onStart: (() -> Void)?

    init(session: IMuxSession, locateBrew: (@MainActor () -> String?)? = nil) {
        self.session = session
        self.locateBrew = locateBrew ?? { [weak session] in
            session?.tmuxInstall.flatMap {
                TmuxUpgradeCommand.brew(forTmux: $0.path, isExecutable: { FileManager.default.isExecutableFile(atPath: $0) })
            }
        }
        self.clientVersion = session.tmuxInstall?.version
    }

    var brew: String? { locateBrew() }

    /// The server is still the old version: the tmux on disk has already been upgraded.
    var serverIsOlder: Bool {
        guard let serverVersion, let clientVersion else { return false }
        return serverVersion != clientVersion
    }

    /// The list for restarting the server (sessions and programs that will end). nil = not connected, no restart offered.
    func serverRestartPlan() -> ServerRestartPlan? { session.connectedServerRestartPlan() }

    /// After confirmation: close the Settings page, restart the server. For the recovery afterward see `IMuxSession.restartServerWhileConnected`.
    func restartServer() {
        onStart?()
        session.restartServerWhileConnected()
    }

    /// Called when "About iMux" opens. `brew info` refreshes Homebrew's index (network, a few seconds).
    func refresh() async {
        if let path = session.tmuxInstall?.path, let version = await TmuxDiscovery.readVersionOffMainThread(at: path) {
            clientVersion = version
        }
        if let reply = await session.runDirect("display-message -p '#{version}'"), !reply.isError {
            serverVersion = reply.lines.first?.trimmingCharacters(in: .whitespaces)
        }
        guard let brew else { brewStatus = nil; return }
        var environment = TmuxInstallAction.environment(brew: brew, base: ProcessInfo.processInfo.environment)
        environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        let output = try? await BoundedSubprocess.runOffMainThread(brew, ["info", "--json=v2", "tmux"],
                                                                   environment: environment, timeout: .seconds(30))
        brewStatus = output.flatMap { $0.status == 0 ? TmuxBrewStatus.parse(Data($0.stdout.utf8)) : nil }
    }

    func upgrade() async {
        guard state != .running, let brew else { return }
        // The upgrade itself does not touch the server, but afterward it is most likely a "version mismatch" that can only be resolved by restarting the server: write the auto backup to disk first.
        session.saveBackupNow?()
        let previous = session.model.selectedSessionID
        // A session left by the last failure: clear it first, to avoid a name clash.
        if session.model.sessions.contains(where: { $0.name == TmuxUpgradeCommand.sessionName }) {
            _ = await session.runDirect("kill-session -t =\(TmuxUpgradeCommand.sessionName)")
        }
        guard let reply = await session.runDirect(TmuxUpgradeCommand.create(brew: brew)), !reply.isError else {
            session.model.setNotice(L10n.tr("Couldn't start the tmux upgrade session.", comment: "Notice"))
            return
        }
        state = .running
        onStart?()
        await session.refreshSnapshot()
        if let sid = upgradeSessionID { session.reveal(sessionID: sid) }

        while true {
            try? await Task.sleep(for: .seconds(1))
            guard let reply = await session.runDirect(TmuxUpgradeCommand.poll), !reply.isError else {
        // The user closed this session themselves: treat as giving up.
                state = .idle
                return
            }
            guard let status = TmuxUpgradeCommand.exitStatus(reply.text) else { continue }
            await finish(status: status, returnTo: previous)
            return
        }
    }

    private var upgradeSessionID: String? {
        session.model.sessions.first(where: { $0.name == TmuxUpgradeCommand.sessionName })?.sessionID
    }

    private func finish(status: Int32, returnTo previous: String?) async {
        guard status == 0 else {
            state = .failed(exitCode: status)
            session.model.setNotice(L10n.tr("tmux upgrade didn't finish (exit code \(Int(status))). The output is in the \(TmuxUpgradeCommand.sessionName) session; close it when you're done.", comment: "Notice"))
            return
        }
        if let previous, session.model.sessions.contains(where: { $0.sessionID == previous }) {
            session.reveal(sessionID: previous)
        }
        if let sid = upgradeSessionID { await session.killSession(sid) }
        await refresh()
        let version = clientVersion ?? brewStatus?.latest ?? ""
        state = .succeeded(version: version)
        session.model.setNotice(serverIsOlder
            ? L10n.tr("tmux \(version) is installed. The running tmux server is still \(serverVersion ?? ""); it switches over after all sessions are closed.", comment: "Notice")
            : L10n.tr("tmux \(version) is installed.", comment: "Notice"))
    }
}
