import CommandBook
import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// Real tmux (isolated socket) + real libproc probing. Time is always injected, scans are always invoked manually
/// via `scanOnce()`: no timers, and no comparing speed against the wall clock.
@Suite("collector: collection, stop classification, no additions when not connected", .serialized, .tmux(.commandBook))
@MainActor
struct CommandObserverTests {
    /// Same shape as `AttachFlowTests.Harness`, see the comments there for the reason.
    private struct Harness {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux: String
        init() throws { tmux = try TmuxDiscovery.find().path }

        @discardableResult
        func cli(_ args: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmux)
            process.arguments = ["-L", socket] + args
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }

        func kill() { _ = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux) }
    }

    private func marker() -> [String] { ["sleep", String(Int.random(in: 800_000...899_999))] }

    /// Run a command in obs:victim and return its digest. victim is the second window: closing it does not take the whole session with it.
    private func startCommand(_ harness: Harness, _ session: IMuxSession,
                              _ argv: [String]) async throws -> ProcessSummary {
        try harness.cli(["new-window", "-t", "obs", "-n", "victim"])
        await session.refreshSnapshot()
        try harness.cli(["send-keys", "-t", "obs:victim", argv.joined(separator: " "), "Enter"])
        return try await waitForProcess(argv: argv)
    }

    private func connect(_ harness: Harness) async throws -> IMuxSession {
        try harness.cli(["new-session", "-d", "-s", "obs", "-n", "main", "-x", "80", "-y", "24"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        return session
    }

    @Test("a command that has run for 30 seconds in a pane is collected, the origin is the session name and window name")
    func admitsPaneCommand() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await connect(harness)
        let argv = marker()
        let started = try await startCommand(harness, session, argv)
        let store = CommandBookStore()
        let at = Date(timeIntervalSince1970: TimeInterval(started.startedAt + 60))
        let observer = CommandObserver(store: store, model: session.model, now: { at }, bootTime: { nil })

        await observer.scanOnce()

        let entry = try #require(store.document.entries.first { $0.command == argv.joined(separator: " ") })
        #expect(entry.origin == .tmux(session: "obs", window: "victim"))
        #expect(store.document.running.runs.contains { $0.entryID == entry.id })
        session.invalidate()
        await session.shutdown()
    }

    @Test("the scan also reads the memory of the pane's process tree; the path bar's line count command can get history_size (spec 2026-10-16-imux-memory-design)")
    func scanRecordsMemoryAndLineCount() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await connect(harness)
        let observer = CommandObserver(store: CommandBookStore(), model: session.model, bootTime: { nil })

        await observer.scanOnce()

        let pane = try #require(session.model.snapshot?.panes.first)
        let memory = try #require(observer.paneProcesses.memoryByPane[pane.paneID])
        #expect(memory.total > 0, "the shell itself takes some memory")
        let total = try #require(observer.paneProcesses.sessionMemory(paneIDs: session.model.paneIDs(in: pane.sessionID)))
        #expect(total.total == memory.total, "only one pane")

        let response = try #require(await session.runDirect(PaneLineCount.command(pane: pane.paneID)))
        #expect(PaneLineCount.parse(response.lines) != nil, "\(response.lines)")
        session.invalidate()
        await session.shutdown()
    }

    @Test("stopped with Ctrl-C (shell still there): removed after two rounds, does not enter the lost list")
    func stoppedInShellIsNotLost() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await connect(harness)
        let argv = marker()
        let started = try await startCommand(harness, session, argv)
        let store = CommandBookStore()
        var at = Date(timeIntervalSince1970: TimeInterval(started.startedAt + 60))
        let observer = CommandObserver(store: store, model: session.model, now: { at }, bootTime: { nil })
        await observer.scanOnce()

        try harness.cli(["send-keys", "-t", "obs:victim", "C-c"])
        try await waitForProcessGone(pid: started.pid)
        at += 10; await observer.scanOnce()
        at += 10; await observer.scanOnce()

        let command = argv.joined(separator: " ")
        let id = try #require(store.document.entries.first { $0.command == command }?.id)
        #expect(!store.document.running.runs.contains { $0.entryID == id })
        #expect(!store.document.running.lost.contains { $0.entryID == id })
        session.invalidate()
        await session.shutdown()
    }

    @Test("pane closed (shell gone too): enters the lost list, the reason is tmux")
    func killedPaneIsLost() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await connect(harness)
        let argv = marker()
        let started = try await startCommand(harness, session, argv)
        let store = CommandBookStore()
        var at = Date(timeIntervalSince1970: TimeInterval(started.startedAt + 60))
        let observer = CommandObserver(store: store, model: session.model, now: { at }, bootTime: { nil })
        await observer.scanOnce()

        try harness.cli(["kill-window", "-t", "obs:victim"])
        try await waitForProcessGone(pid: started.pid)
        at += 10; await observer.scanOnce()
        at += 10; await observer.scanOnce()

        let command = argv.joined(separator: " ")
        let id = try #require(store.document.entries.first { $0.command == command }?.id)
        let lost = try #require(store.document.running.lost.first { $0.entryID == id })
        #expect(lost.lostReason == .tmux)
        #expect(lost.session == "obs")
        session.invalidate()
        await session.shutdown()
    }

    @Test("when not connected: not one command under tmux is added")
    func notConnectedAddsNothingFromTmux() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "obs", "-n", "main", "-x", "80", "-y", "24"])
        let argv = marker()
        try harness.cli(["send-keys", "-t", "obs:main", argv.joined(separator: " "), "Enter"])
        let started = try await waitForProcess(argv: argv)
        let store = CommandBookStore()
        let at = Date(timeIntervalSince1970: TimeInterval(started.startedAt + 60))
        let observer = CommandObserver(store: store, model: AppModel(), now: { at }, bootTime: { nil })

        await observer.scanOnce()

        #expect(!store.document.entries.contains { $0.command == argv.joined(separator: " ") })
    }

    @Test("at startup: the run in the file is gone, the boot time changed too, enters the lost list, the reason is reboot")
    func startupClassification() async throws {
        let store = CommandBookStore()
        let id = UUID()
        store.update { doc in
            let key = ObservedKey(command: "pnpm dev", cwd: "/p")
            let run = RunIdentity(pid: 999_999, startedAtSeconds: 1)
            doc.entries = [CommandEntry(id: id, command: "pnpm dev", cwd: "/p", observed: key,
                                        origin: .external(terminal: "Wave"), needsCompletion: false,
                                        firstSeenAt: .distantPast, lastSeenAt: .distantPast,
                                        runCount: 1, lastRun: run)]
            doc.running.bootTime = Date(timeIntervalSince1970: 1_000)
            doc.running.runs = [RunRecord(entryID: id, run: run,
                                          shell: RunIdentity(pid: 999_998, startedAtSeconds: 1),
                                          origin: .external(terminal: "Wave"))]
        }
        let observer = CommandObserver(store: store, model: AppModel(),
                                       bootTime: { Date(timeIntervalSince1970: 9_000) })
        await observer.scanOnce()
        #expect(store.document.running.lost.first { $0.entryID == id }?.lostReason == .reboot)
    }
}
