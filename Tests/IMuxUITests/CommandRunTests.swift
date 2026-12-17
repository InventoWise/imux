import CommandBook
import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore

private struct NoProcessProbe: ProcessProbe {
    func summaries() throws -> [ProcessSummary] { [] }
    func details(pid: Int32) -> ProcessDetails? { nil }
}

@Suite("Quick Launch: single run and switch over", .serialized, .tmux(.commandBook))
@MainActor
struct CommandRunTests {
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

    let now = Date(timeIntervalSince1970: 1_789_800_000)

    private func coordinator(_ session: IMuxSession, command: String, cwd: String) -> (CommandBookCoordinator, UUID) {
        let store = CommandBookStore()
        var id: UUID?
        store.update { id = $0.addManual(command: command, cwd: cwd, title: nil, now: now) }
        return (CommandBookCoordinator(session: session, store: store, probe: NoProcessProbe(), now: { self.now }),
                id!)
    }

    /// Connect and select `base`: a single run does **not** go into the current session (spec 2026-10-24-imux-one-command-one-session-design).
    private func connect(_ harness: Harness) async throws -> IMuxSession {
        try harness.cli(["new-session", "-d", "-s", "base", "-x", "80", "-y", "24"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let base = try #require(session.model.sessions.first { $0.name == "base" })
        session.reveal(sessionID: base.sessionID)
        return session
    }

    @Test("run a manually added command: does not go into the currently selected session, opens a new session named after the command; the command is a child of the shell, and switches over")
    func runsInOwnSessionAndFocuses() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await connect(harness)
        let argv = ["sleep", String(Int.random(in: 800_000...899_999))]
        let (coordinator, id) = coordinator(session, command: argv.joined(separator: " "),
                                            cwd: NSTemporaryDirectory())

        let outcome = await coordinator.run(entryID: id)

        guard case .launched(let windowID) = outcome else {
            Issue.record("Should start successfully, got \(String(describing: outcome))")
            return
        }
        let owner = session.model.snapshot?.windows.first { $0.windowID == windowID }?.sessionID
        #expect(session.model.sessions.first { $0.sessionID == owner }?.name == argv.joined(separator: " "))
        let base = try #require(session.model.sessions.first { $0.name == "base" })
        #expect(session.model.tabs(in: base.sessionID).count == 1, "no extra window in base")
        #expect(session.model.selectedWindowID == windowID)
        let process = try await waitForProcess(argv: argv)
        let parent = try #require(try LibprocProcessProbe().summaries().first { $0.pid == process.ppid })
        #expect(CandidateSelector.shellNames.contains(parent.name))
        session.invalidate()
        await session.shutdown()
    }

    @Test("already running in tmux: switch to that window, do not start another")
    func switchesToRunningWindow() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await connect(harness)
        try harness.cli(["new-window", "-d", "-t", "base", "-n", "server"])
        await session.refreshSnapshot()
        let target = try #require(session.model.snapshot?.windows.first { $0.name == "server" }?.windowID)
        let (coordinator, id) = coordinator(session, command: "pnpm dev", cwd: NSTemporaryDirectory())
        let windowsBefore = session.model.snapshot?.windows.count

        await coordinator.perform(.switchTo(session: "base", window: "server"), entryID: id)

        #expect(session.model.selectedWindowID == target)
        #expect(session.model.snapshot?.windows.count == windowsBefore)
        session.invalidate()
        await session.shutdown()
    }

    @Test("directory does not exist: does not start, shows a notice and opens the edit sheet")
    func missingDirectoryOpensEditor() async {
        let (coordinator, id) = coordinator(IMuxSession(), command: "make",
                                            cwd: "/nonexistent-\(UUID().uuidString)")
        let outcome = await coordinator.run(entryID: id)
        guard case .failed(let reason) = outcome else {
            Issue.record("Should fail, got \(String(describing: outcome))")
            return
        }
        #expect(reason.hasPrefix("Folder not found"))
        #expect(coordinator.session.model.notice == reason)
        #expect(coordinator.editor?.mode == .edit(id))
    }

    @Test("needs completion: Enter opens the edit sheet, does not start")
    func incompleteOpensEditor() async {
        let (coordinator, id) = coordinator(IMuxSession(), command: "deploy --token=\(SecretRedactor.placeholder)",
                                            cwd: NSTemporaryDirectory())
        await coordinator.perform(.complete, entryID: id)
        #expect(coordinator.editor?.mode == .edit(id))
        #expect(await coordinator.run(entryID: id) == nil)
    }

    @Test("running in another terminal: only says where it is")
    func externalShowsWhere() async {
        let (coordinator, id) = coordinator(IMuxSession(), command: "ssh host", cwd: NSTemporaryDirectory())
        await coordinator.perform(.showWhere(terminal: "Wave"), entryID: id)
        #expect(coordinator.session.model.notice?.contains("Wave") == true)
        #expect(coordinator.editor == nil)
    }

    @Test("save edit: written to the document and the sheet closes")
    func commitSavesAndCloses() async throws {
        let (coordinator, id) = coordinator(IMuxSession(), command: "make", cwd: NSTemporaryDirectory())
        coordinator.presentEditor(entryID: id)
        coordinator.editor?.title = "Build"
        await coordinator.commitEditor(andRun: false)
        #expect(coordinator.editor == nil)
        #expect(coordinator.store.document.entry(id: id)?.title == "Build")
    }
}
