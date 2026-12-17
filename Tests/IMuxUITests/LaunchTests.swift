import CommandBook
import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore

@Suite("launch through the command pipeline", .serialized, .tmux(.commandBook))
@MainActor
struct LaunchTests {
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

    private func connect(_ harness: Harness) async throws -> IMuxSession {
        try harness.cli(["new-session", "-d", "-s", "base", "-x", "80", "-y", "24"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        return session
    }

    private func item(_ argv: [String], cwd: String, session: String? = nil) -> LaunchItem {
        let command = argv.joined(separator: " ")
        return LaunchItem(entryID: UUID(), command: command, cwd: cwd,
                          windowName: LaunchPlanner.windowName(for: command), session: session)
    }

    private func marker() -> [String] { ["sleep", String(Int.random(in: 700_000...799_999))] }

    /// The directory name carries `#{session_name}`: `-c` is expanded as a format (measured on tmux 3.6a), and without escaping it goes to the wrong directory.
    private func trickyDirectory() throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("imux-launch-#{session_name}-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func resolved(_ path: String?) -> String? {
        path.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    }

    @Test("no origin: enters a new session named after the command; the command is a child of the shell; cwd unchanged")
    func externalItemGoesToNewSession() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await connect(harness)
        let directory = try trickyDirectory()
        let argv = marker()
        let launch = item(argv, cwd: directory)

        let outcomes = await session.launch([launch])

        guard case .launched = outcomes[launch.entryID] else {
            Issue.record("Should start successfully, got \(String(describing: outcomes[launch.entryID]))")
            return
        }
        #expect(session.model.sessions.map(\.name).sorted() == ["base", launch.windowName].sorted())
        let process = try await waitForProcess(argv: argv)
        let probe = LibprocProcessProbe()
        #expect(resolved(probe.details(pid: process.pid)?.cwd) == resolved(directory))
        let parent = try #require(try probe.summaries().first { $0.pid == process.ppid })
        #expect(CandidateSelector.shellNames.contains(parent.name))
        session.invalidate()
        await session.shutdown()
    }

    @Test("two without an origin: one session each; starting the same command again appends -2 to the name")
    func externalItemsGetTheirOwnSessions() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await connect(harness)
        let directory = NSTemporaryDirectory()
        let argv = marker()
        let first = item(marker(), cwd: directory), second = item(argv, cwd: directory), again = item(argv, cwd: directory)

        let outcomes = await session.launch([first, second, again])

        let windows = [first, second, again].compactMap { launch -> String? in
            if case .launched(let id) = outcomes[launch.entryID] { id } else { nil }
        }
        let owners = Set(session.model.snapshot?.windows
            .filter { windows.contains($0.windowID) }.map(\.sessionID) ?? [])
        #expect(windows.count == 3)
        #expect(owners.count == 3)
        #expect(session.model.sessions.contains { $0.name == second.windowName + "-2" })
        session.invalidate()
        await session.shutdown()
    }

    @Test("the tmux-origin session does not exist: rebuilt under the original name, # in the name kept as is")
    func recreatesSessionByName() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await connect(harness)
        let launch = item(marker(), cwd: NSTemporaryDirectory(), session: "api#1")

        _ = await session.launch([launch])

        #expect(session.model.sessions.contains { $0.name == "api#1" })
        session.invalidate()
        await session.shutdown()
    }

    @Test("target session exists, no reusable window: opens a new session named after the command, does not add a window to the target")
    func busyTargetGetsItsOwnSession() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await connect(harness)
        let launch = item(marker(), cwd: NSTemporaryDirectory(), session: "base")

        _ = await session.launch([launch])

        let base = try #require(session.model.sessions.first { $0.name == "base" })
        #expect(session.model.tabs(in: base.sessionID).count == 1)
        #expect(session.model.sessions.contains { $0.name == launch.windowName })
        session.invalidate()
        await session.shutdown()
    }

    @Test("target session has an idle origin window: type into it, do not open a new one")
    func reusesIdleOriginWindow() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let directory = NSTemporaryDirectory()
        try harness.cli(["new-session", "-d", "-s", "base", "-n", "node", "-c", directory, "-x", "80", "-y", "24"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.isIdleShell = { CandidateSelector.shellNames.contains($0.currentCommand) }
        try await session.start()
        let command = marker().joined(separator: " ")
        let launch = LaunchItem(entryID: UUID(), command: command, cwd: directory,
                                windowName: LaunchPlanner.windowName(for: command), session: "base",
                                reuseWindowName: "node")

        let outcome = await session.launch([launch])[launch.entryID]

        let base = try #require(session.model.sessions.first { $0.name == "base" })
        #expect(outcome == .launched(windowID: try #require(session.model.tabs(in: base.sessionID).first?.windowID)))
        #expect(session.model.sessions.count == 1)
        session.invalidate()
        await session.shutdown()
    }

    @Test("restore from the auto backup: when the target session exists, windows are added into it as originally")
    func backupRestoreAppendsWindow() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await connect(harness)
        let command = marker().joined(separator: " ")
        let launch = LaunchItem(entryID: UUID(), command: command, cwd: NSTemporaryDirectory(),
                                windowName: "srv", session: "base", restoresLayout: true)

        _ = await session.launch([launch])

        let base = try #require(session.model.sessions.first { $0.name == "base" })
        #expect(session.model.tabs(in: base.sessionID).map(\.name).contains("srv"))
        #expect(session.model.sessions.count == 1)
        session.invalidate()
        await session.shutdown()
    }

    @Test("directory does not exist: this item fails with a reason, other items are unaffected")
    func missingDirectoryFails() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await connect(harness)
        let bad = item(marker(), cwd: "/nonexistent-\(UUID().uuidString)")
        let good = item(marker(), cwd: NSTemporaryDirectory())

        let outcomes = await session.launch([bad, good])

        guard case .failed(let reason) = outcomes[bad.entryID] else {
            Issue.record("Should fail")
            return
        }
        #expect(reason.contains("Folder not found"))
        if case .launched = outcomes[good.entryID] {} else { Issue.record("The other item should succeed") }
        session.invalidate()
        await session.shutdown()
    }
}
