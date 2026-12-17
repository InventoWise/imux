import CommandBook
import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// Auto backup end to end (spec 2026-10-18-imux-runbook-auto-backup-design §7): real tmux, isolated socket,
/// creating / closing sessions changes the backup accordingly; after `kill-server` the backup is still there, and after the new server connects the original names, start directories and windows are restored from it.
@Suite("auto backup: real tmux", .serialized, .tmux(.commandBook))
@MainActor
struct AutoBackupIntegrationTests {
    private struct NoProcessProbe: ProcessProbe {
        func summaries() throws -> [ProcessSummary] { [] }
        func details(pid: Int32) -> ProcessDetails? { nil }
    }

    private struct Harness {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux: String
        init() throws { tmux = try TmuxDiscovery.find().path }
        func cli(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmux)
            process.arguments = ["-L", socket] + args
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
        }
        func kill() { _ = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux) }
    }

    private func directory(_ name: String) throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("imux-backup-\(name)-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // /var is a symlink to /private/var: the pane's current directory is read back as the resolved path.
        // Do not use `resolvingSymlinksInPath`: it would instead strip /private.
        guard let resolved = realpath(url.path, nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func waitUntil(_ bound: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: bound)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test("creating / closing sessions changes it; the backup survives killing the server, and the original names, start directories and windows are restored on the new server")
    func backupSurvivesServerRestart() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let home = try directory("home"), main = try directory("main"), logs = try directory("logs")
        try harness.cli(["new-session", "-d", "-s", "base", "-x", "80", "-y", "24"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        let coordinator = CommandBookCoordinator(session: session, store: CommandBookStore(), probe: NoProcessProbe())
        coordinator.startAutoBackup()
        try await session.start()
        let firstServer = try #require(session.serverIdentity)
        func names() -> [String] { coordinator.store.document.autoBackup.sessions.map(\.name) }
        func backed(_ name: String) -> BackupSession? {
            coordinator.store.document.autoBackup.sessions.first { $0.name == name }
        }
        #expect(await waitUntil { names() == ["base"] }, "got \(names())")

        // Create: start directory home, the first window's shell moves to main (different from the start directory), the second window is in logs.
        try harness.cli(["new-session", "-d", "-s", "work", "-c", home, "-n", "main", "-x", "80", "-y", "24"])
        try harness.cli(["respawn-pane", "-k", "-t", "work:main", "-c", main])
        try harness.cli(["new-window", "-d", "-t", "work:", "-n", "logs", "-c", logs])
        try harness.cli(["new-session", "-d", "-s", "tmp"])
        #expect(await waitUntil {
            backed("work")?.windows.map(\.name) == ["main", "logs"] && backed("work")?.windows.first?.cwd == main
                && backed("tmp") != nil
        }, "got \(coordinator.store.document.autoBackup)")
        #expect(backed("work")?.path == home)
        #expect(backed("work")?.windows.last?.cwd == logs)

        // Close: sessions closed within the same server are removed from the backup.
        try harness.cli(["kill-session", "-t", "=tmp"])
        #expect(await waitUntil { backed("tmp") == nil }, "got \(names())")

        // The server is gone (2 sessions when killed): auto reconnect, no sessions, auto rebuild the structure from the backup (spec §5.0 B).
        try harness.cli(["kill-server"])
        // Wait for the server to change first: after kill-server the old connection takes a while to drop, looking too early sees the old sessions.
        // Disconnect → reconnect → start server → create windows one by one; 10 seconds is not enough under full parallel load (measured), relaxed to 30 seconds.
        #expect(await waitUntil(.seconds(30)) {
            session.serverIdentity != firstServer && Set(session.model.sessions.map(\.name)) == ["base", "work"]
                && session.isConnected && session.model.notice != nil
        }, "got \(session.model.sessions.map(\.name)) \(session.model.status)")
        await session.refreshSnapshot()
        let snapshot = try #require(session.model.snapshot)
        let work = try #require(snapshot.sessions.first { $0.name == "work" })
        #expect(work.path == home)
        #expect(snapshot.windows(inSession: work.sessionID).map(\.name) == ["main", "logs"])
        #expect(await waitUntil {
            session.model.snapshot.map { snap in
                snap.windows(inSession: work.sessionID).compactMap { session.model.activePane(inWindow: $0.windowID)?.currentPath }
            } == [main, logs]
        }, "the first window moved to its own directory (respawn-pane), the second is in logs")
        #expect(session.model.notice?.contains("Restored 2 sessions") == true, "got \(String(describing: session.model.notice))")
        #expect(coordinator.launchSheet == nil, "auto restore does not show the panel")
        // After restore the same-named session is back: no longer carried, the group header no longer offers "Restore".
        #expect(await waitUntil { backed("work")?.carried == false && backed("base")?.carried == false })
        #expect(coordinator.restorableBackupSessions.isEmpty)
        session.invalidate()
        await session.shutdown()
    }

    /// Only a disconnect (the server is still there): auto reconnect once, do not rebuild. Server gone but only 1 session left:
    /// it may have been closed by the user (indistinguishable from kill-server), so do not auto rebuild; the recovery page and the panel stay available as usual.
    @Test("disconnect only: auto reconnect; with only 1 session left a vanished server is not auto rebuilt, the recovery page button goes through the panel")
    func disconnectAndSingleSession() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "api", "-x", "80", "-y", "24"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        let coordinator = CommandBookCoordinator(session: session, store: CommandBookStore(), probe: NoProcessProbe())
        coordinator.startAutoBackup()
        try await session.start()
        #expect(await waitUntil { coordinator.store.document.autoBackup.sessions.map(\.name) == ["api"] })

        // Disconnect only: the control connection is kicked, the server and sessions are still there → auto reconnect, build nothing.
        try harness.cli(["detach-client", "-s", "api"])
        #expect(await waitUntil {
            if case .connected = session.model.status { session.model.sessions.map(\.name) == ["api"] } else { false }
        }, "got \(session.model.status)")
        #expect(coordinator.launchSheet == nil)

        // Server gone, only 1 left: after auto reconnect it stays on no sessions, no auto rebuild.
        try harness.cli(["kill-server"])
        #expect(await waitUntil { session.model.status == .noSessions }, "got \(session.model.status)")
        try await Task.sleep(for: .milliseconds(500))
        #expect(session.model.status == .noSessions, "no auto rebuild")
        #expect(coordinator.offersBackupRestoreOnRecoveryPage)
        await coordinator.restoreBackupFromRecoveryPage()
        let sheet = try #require(coordinator.launchSheet)
        #expect(sheet.offer.items.compactMap(\.session) == ["api"])
        await sheet.startAll(using: session)
        #expect(await waitUntil { session.model.sessions.map(\.name) == ["api"] })
        session.invalidate()
        await session.shutdown()
    }

    /// Restart while "About iMux" is connected (owner decision, 2026-10-22): the list comes from the snapshot; `kill-server` goes through the pipe and does not wait for the reply;
    /// after the disconnect the coordinator auto reconnects, and on the new server commands are restored too — the same outcome as the version mismatch page path.
    /// Once a restart is confirmed (`serverRestartRequested`) commands are restored too, regardless of the session count (spec §5.0 C);
    /// the version mismatch page path only has `restartServer` set this flag, and the restore afterwards is the same code as here.
    @Test("restart server from the About page: list from the snapshot, kill-server goes through the pipe, after auto reconnect commands are restored too")
    func restartWhileConnectedRunsCommands() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let dir = try directory("about")
        try harness.cli(["new-session", "-d", "-s", "api", "-n", "srv", "-c", dir, "-x", "80", "-y", "24"])
        let marker = "sleep \(Int.random(in: 500_000...599_999))"
        let store = CommandBookStore()
        store.update { _ = $0.addManual(command: marker, cwd: dir, title: nil, now: Date()) }
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        let coordinator = CommandBookCoordinator(session: session, store: store)
        coordinator.startAutoBackup()
        try await session.start()
        try harness.cli(["send-keys", "-t", "api:srv", marker, "Enter"])
        let argv = marker.split(separator: " ").map(String.init)
        let first = try await waitForProcess(argv: argv)
        // Manually added entries have no 30-second threshold: one scan records them as running, and the backup carries the command along.
        await coordinator.observer.scanOnce()
        #expect(await waitUntil { coordinator.store.document.autoBackup.sessions.first?.windows.first?.commands.count == 1 },
                "got \(coordinator.store.document.autoBackup)")
        await session.refreshSnapshot()

        let plan = try #require(session.connectedServerRestartPlan())
        #expect(plan.sessions.map(\.session) == ["api"])
        #expect(plan.sessions.first?.commands.contains("sleep") == true, "got \(plan)")

        session.restartServerWhileConnected()
        #expect(session.serverRestartRequested)
        try await waitForProcessGone(pid: first.pid)
        let again = try await waitForProcess(argv: argv, bound: .seconds(15))
        #expect(again.pid != first.pid)
        #expect(session.model.sessions.map(\.name) == ["api"])
        #expect(session.model.notice?.contains("commands from the auto backup") == true, "got \(String(describing: session.model.notice))")
        #expect(!session.serverRestartRequested, "cleared once used")
        session.invalidate()
        await session.shutdown()
    }

    @Test("no restart list on the About page and no kill-server when not connected")
    func restartWhileDisconnectedIsNoop() {
        let session = IMuxSession()
        #expect(session.connectedServerRestartPlan() == nil)
        session.restartServerWhileConnected()
        #expect(!session.serverRestartRequested)
    }
}
