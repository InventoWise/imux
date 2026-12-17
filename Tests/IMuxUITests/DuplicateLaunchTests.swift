import CommandBook
import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// Before a just-started entry is recognized by a scan, every entry point treats it as running (`RecentLaunches`). No tmux needed.
@Suite("duplicate launch: just started")
@MainActor
struct DuplicateLaunchGuardTests {
    private struct NoProcessProbe: ProcessProbe {
        func summaries() throws -> [ProcessSummary] { [] }
        func details(pid: Int32) -> ProcessDetails? { nil }
    }

    @Test("just launched: running again on the row shows a notice and does not start; in the project launch panel it is marked as already running; recovers after 15 seconds")
    func pendingBlocksEveryEntry() async throws {
        var clock = Date(timeIntervalSince1970: 1_789_900_000)
        let store = CommandBookStore()
        var id: UUID?, project: UUID?
        store.update { doc in
            id = doc.addManual(command: "pnpm dev", cwd: NSTemporaryDirectory(), title: nil, now: clock)
            project = doc.addProject(name: "full set", items: [ProjectItem(entryID: id!, session: nil, window: nil)], now: clock)
        }
        let entryID = try #require(id)
        let coordinator = CommandBookCoordinator(session: IMuxSession(), store: store, probe: NoProcessProbe(),
                                                 now: { clock })
        coordinator.noteLaunched([entryID: .launched(windowID: "@1"), UUID(): .failed("x")])
        #expect(coordinator.pendingLaunches == [entryID], "failed ones are not recorded")

        #expect(await coordinator.run(entryID: entryID) == nil)
        #expect(coordinator.session.model.notice?.contains("just started") == true)

        coordinator.presentProjectLaunch(projectID: try #require(project))
        let sheet = try #require(coordinator.launchSheet)
        #expect(sheet.isAlreadyRunning(entryID))
        coordinator.launchSheet = nil

        clock = clock.addingTimeInterval(RecentLaunches.window)
        #expect(coordinator.pendingLaunches.isEmpty)
    }
}

/// A same-named, idle window with the same directory is reused instead of opening another (real tmux, isolated socket).
@Suite("launch: reuse an idle same-named window", .serialized, .tmux(.commandBook))
@MainActor
struct IdleWindowReuseTests {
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

    private func directory() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("imux-reuse-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func windows(_ session: IMuxSession, _ name: String) -> [TmuxWindowInfo] {
        guard let id = session.model.sessions.first(where: { $0.name == name })?.sessionID else { return [] }
        return session.model.snapshot?.windows(inSession: id) ?? []
    }

    @Test("project launch: type the command into an idle same-named window, no extra window; once it is running a same-named one opens a new session")
    func reusesIdleWindow() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let dir = try directory()
        try harness.cli(["new-session", "-d", "-s", "api", "-n", "srv", "-c", dir, "-x", "80", "-y", "24"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        let store = CommandBookStore()
        let marker = "sleep \(Int.random(in: 600_000...699_999))"
        var first: UUID?, second: UUID?, project: UUID?
        store.update { doc in
            first = doc.addManual(command: marker, cwd: dir, title: "srv", now: Date())
            second = doc.addManual(command: "sleep \(Int.random(in: 500_000...599_999))", cwd: dir, title: "srv", now: Date())
            project = doc.addProject(name: "full set", items: [ProjectItem(entryID: first!, session: "api", window: "srv")],
                                     now: Date())
        }
        let coordinator = CommandBookCoordinator(session: session, store: store)
        coordinator.start()
        defer { coordinator.stop() }
        try await session.start()
        // The process tree needs a scan round to know for sure that "there is no process underneath" (a new pane counts as unknown and is not reused).
        await coordinator.observer.scanOnce()
        let srv = try #require(windows(session, "api").first)

        coordinator.presentProjectLaunch(projectID: try #require(project))
        let sheet = try #require(coordinator.launchSheet)
        await sheet.startAll(using: session)
        #expect(sheet.outcomes[try #require(first)] == .launched(windowID: srv.windowID), "got \(sheet.outcomes)")
        #expect(windows(session, "api").count == 1)
        #expect(coordinator.pendingLaunches.contains(try #require(first)), "launches from the panel are also recorded in the just-started list")
        coordinator.launchSheet = nil
        let process = try await waitForProcess(argv: marker.split(separator: " ").map(String.init))
        let pane = try #require(session.model.snapshot?.panes(inWindow: srv.windowID).first)
        #expect(process.ppid == pane.panePID)

        // It is running: the same-named window is no longer idle, the other one opens a new session, no window is added to api
        // (spec 2026-10-24-imux-one-command-one-session-design).
        await coordinator.observer.scanOnce()
        let item = LaunchItem(entryID: try #require(second), command: "sleep 1", cwd: dir, windowName: "srv", session: "api")
        let outcome = await session.launch([item])[item.entryID]
        guard case .launched(let windowID) = outcome else {
            Issue.record("Should start successfully, got \(String(describing: outcome))")
            return
        }
        #expect(windowID != srv.windowID)
        #expect(windows(session, "api").count == 1)
        #expect(windows(session, "srv").map(\.windowID) == [windowID])
        session.invalidate()
        await session.shutdown()
    }
}
