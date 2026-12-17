import CommandBook
import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// spec 2026-10-16-imux-memory-design.md §3.6: baseline, reclaim plan, controlled restart.
@Suite("reclaim memory: baseline, plan, controlled restart", .serialized, .tmux(.commandBook))
@MainActor
struct MemoryReclaimTests {
    private func process(_ pid: Int32, _ name: String, _ mb: UInt64, startedAt: Int64 = 1000) -> ProcessMemory {
        ProcessMemory(name: name, bytes: mb << 20, pid: pid, startedAt: startedAt)
    }

    private func pane(_ processes: [ProcessMemory], shell: Int32 = 10) -> PaneMemory {
        PaneMemory(total: processes.reduce(0) { $0 + $1.bytes }, top: [], processes: processes, shellPID: shell)
    }

    // MARK: - Baseline

    @Test("baseline: recorded only when first seen, unchanged afterwards; deleted when the process is gone; seen within 60 seconds counts as \"at start\"")
    func baselines() {
        let early = Date(timeIntervalSince1970: 1030)
        var map = MemoryBaseline.update([:], with: [process(11, "node", 40)], now: early)
        #expect(map[ProcessKey(pid: 11, startedAt: 1000)] == MemoryBaseline(bytes: 40 << 20, nearStart: true))
        map = MemoryBaseline.update(map, with: [process(11, "node", 127), process(12, "esbuild", 9)],
                                    now: Date(timeIntervalSince1970: 5000))
        #expect(map[ProcessKey(pid: 11, startedAt: 1000)]?.bytes == 40 << 20, "existing ones are left alone")
        #expect(map[ProcessKey(pid: 12, startedAt: 1000)]?.nearStart == false, "only seen 4000 seconds after it started")
        map = MemoryBaseline.update(map, with: [process(12, "esbuild", 9)], now: Date(timeIntervalSince1970: 5010))
        #expect(map[ProcessKey(pid: 11, startedAt: 1000)] == nil, "the process is gone")
    }

    // MARK: - Plan

    private let entry = (command: "npm run dev", cwd: "/tmp/api", needsCompletion: false)

    @Test("restartable categories: reclaimable = now − baseline, shell does not count; menu and confirm dialog text")
    func restartPlan() throws {
        let memory = pane([process(10, "zsh", 2), process(11, "node", 127)])
        let baselines = [ProcessKey(pid: 11, startedAt: 1000): MemoryBaseline(bytes: 40 << 20, nearStart: true)]
        let plan = try #require(ReclaimPlan.make(paneID: "%3", name: "node", category: .devServer, memory: memory,
                                                 baselines: baselines, entry: entry))
        #expect(plan.current == 127 << 20 && plan.reclaimable == 87 << 20)
        #expect(plan.menuTitle == "Restart node, reclaiming about 87MB…")
        #expect(plan.benefit == "Using 127MB now, about 40MB at startup; about 87MB can be reclaimed. Usage grows again as it runs.")
        #expect(plan.risks == ["Requests in progress are interrupted; the service stops for a few seconds and the port is briefly unavailable"])
    }

    @Test("ssh, editors, AI assistants, idle shells, others: no plan")
    func notRestartable() {
        let memory = pane([process(11, "x", 50)])
        for category in [ProcessCategory.remote, .editor, .aiAssistant, .idleShell, .database, .other] {
            #expect(ReclaimPlan.make(paneID: "%1", name: "x", category: category, memory: memory,
                                     baselines: [:], entry: entry) == nil, "\(category)")
        }
    }

    @Test("not collected or redacted: stop only, release all; a baseline seen only later needs explaining; ngrok gets a warning that the address will change")
    func stopOnlyAndWarnings() throws {
        let memory = pane([process(11, "ngrok", 14)])
        let stop = try #require(ReclaimPlan.make(paneID: "%2", name: "ngrok", category: .tunnel, memory: memory,
                                                 baselines: [:], entry: nil))
        #expect(!stop.restarts && stop.reclaimable == 14 << 20)
        #expect(stop.menuTitle == "Stop ngrok, freeing 14MB (won't rerun)…")
        #expect(stop.risks.contains { $0.contains("public address may change") })
        #expect(stop.risks.contains { $0.contains("has not recorded") })

        let redacted = try #require(ReclaimPlan.make(
            paneID: "%2", name: "node", category: .devServer, memory: pane([process(11, "node", 120)]),
            baselines: [:], entry: (command: "X=<隐去> node", cwd: "/tmp", needsCompletion: true)))
        #expect(!redacted.restarts && redacted.stopOnlyReason?.contains("redacted secret") == true)

        let late = try #require(ReclaimPlan.make(
            paneID: "%2", name: "node", category: .devServer, memory: pane([process(11, "node", 120)]),
            baselines: [ProcessKey(pid: 11, startedAt: 1000): MemoryBaseline(bytes: 100 << 20, nearStart: false)],
            entry: entry))
        // The baseline was seen when iMux was opened later: it cannot be used for calculation (user screenshot: a 2.8GB node once showed "reclaim about 4MB"), only the upper bound is given.
        #expect(late.isUpperBound && late.reclaimable == 120 << 20)
        #expect(late.menuTitle == "Restart node, reclaiming up to 120MB…")
        #expect(late.benefit.contains("startup usage is unknown"))
    }

    @Test("learned the startup footprint of the same command: also estimated by it when iMux is opened later")
    func learnedStartup() throws {
        var plan = try #require(ReclaimPlan.make(
            paneID: "%2", name: "node", category: .devServer, memory: pane([process(11, "node", 2800)]),
            baselines: [ProcessKey(pid: 11, startedAt: 1000): MemoryBaseline(bytes: 2796 << 20, nearStart: false)],
            entry: entry))
        plan.learnedStartup = 300 << 20
        #expect(!plan.isUpperBound && plan.reclaimable == 2500 << 20)
        #expect(plan.menuTitle == "Restart node, reclaiming about 2.4GB…")
        #expect(plan.benefit.contains("about 300MB after its last start"))
        #expect(plan.startupKey == "/tmp/api\u{0}npm run dev")
    }

    @Test("rerun text: type directly when the directory matches, prefix cd when it does not (quoted by shell rules)")
    func typedText() throws {
        let plan = try #require(ReclaimPlan.make(paneID: "%3", name: "node", category: .devServer,
                                                 memory: pane([process(11, "node", 1)]), baselines: [:],
                                                 entry: (command: "npm run dev", cwd: "/tmp/my api", needsCompletion: false)))
        #expect(plan.typedText(currentPath: "/tmp/my api/") == "npm run dev")
        #expect(plan.typedText(currentPath: "/tmp") == "cd '/tmp/my api' && npm run dev")
    }

    // MARK: - Real tmux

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

    private func waitFor(_ session: IMuxSession, pane: String, command: String) async -> Bool {
        for _ in 0..<50 {
            await session.refreshSnapshot()
            if session.model.snapshot?.pane(pane)?.currentCommand == command { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    @Test("controlled restart: Ctrl-C stops the foreground program, and after returning to the shell rerun the original command")
    func restartsInRealPane() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "mem", "-x", "80", "-y", "24"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let paneID = try #require(session.model.snapshot?.panes.first?.paneID)
        let first = "sleep \(Int.random(in: 700_000...799_999))"
        let second = "sleep \(Int.random(in: 800_000...899_999))"
        try harness.cli(["send-keys", "-t", paneID, first, "Enter"])
        #expect(await waitFor(session, pane: paneID, command: "sleep"))

        let book = CommandBookCoordinator(session: session, store: CommandBookStore())
        let cwd = session.model.snapshot?.pane(paneID)?.currentPath ?? NSHomeDirectory()
        let plan = ReclaimPlan(paneID: paneID, name: "sleep", category: .devServer, current: 1, baseline: 1,
                               baselineNearStart: true, command: second, cwd: cwd, stopOnlyReason: nil)
        await book.reclaim(plan, reportAfter: .zero)

        #expect(await waitFor(session, pane: paneID, command: "sleep"), "the original command runs again")
        let screen = try harness.cli(["capture-pane", "-p", "-t", paneID])
        #expect(screen.contains(second), "what was typed is the recorded command\n\(screen)")
        session.invalidate()
        await session.shutdown()
    }

    /// No manual `refreshSnapshot`, only wait for the format subscription to report by itself: after a manual refresh turns the snapshot into `sleep`, the subscription side's
    /// previous value is still shell, and returning to the shell after Ctrl-C is "no change" and not reported again, so a poll waiting for it to stop would keep seeing `sleep`.
    /// In production `PaneProcessWatcher` (kqueue) backs it up; this test does not start it.
    private func waitForSubscribed(_ session: IMuxSession, pane: String, command: String) async -> Bool {
        for _ in 0..<50 {
            if session.model.snapshot?.pane(pane)?.currentCommand == command { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    @Test("stop and restart in the port view: stop returns to the prompt, restart reruns the recorded command in the same pane")
    func portViewStopAndRestart() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "port", "-x", "80", "-y", "24"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let paneID = try #require(session.model.snapshot?.panes.first?.paneID)
        let book = CommandBookCoordinator(session: session, store: CommandBookStore())
        let cwd = session.model.snapshot?.pane(paneID)?.currentPath ?? NSHomeDirectory()

        let first = "sleep \(Int.random(in: 700_000...799_999))"
        try harness.cli(["send-keys", "-t", paneID, first, "Enter"])
        #expect(await waitForSubscribed(session, pane: paneID, command: "sleep"))
        // Not collected by the notebook: can stop, cannot restart, the reason is written for the hover.
        let control = try #require(book.paneControl(paneID: paneID))
        #expect(!control.canRestart)
        let stopped = await book.stop(control)
        #expect(stopped.hasPrefix("Stopped"), "\(stopped)")
        #expect(book.paneControl(paneID: paneID) == nil, "no stop is offered after returning to an idle shell")

        try harness.cli(["send-keys", "-t", paneID, first, "Enter"])
        #expect(await waitForSubscribed(session, pane: paneID, command: "sleep"))
        let second = "sleep \(Int.random(in: 800_000...899_999))"
        let restartable = PaneControl(paneID: paneID, name: "sleep", command: second, cwd: cwd, restartBlocker: nil)
        let restarted = await book.restart(restartable)
        #expect(restarted.hasPrefix("Reran in"), "\(restarted)")
        #expect(await waitFor(session, pane: paneID, command: "sleep"), "the original command runs again")
        let screen = try harness.cli(["capture-pane", "-p", "-t", paneID])
        #expect(screen.contains(second), "what was typed is the recorded command\n\(screen)")
        session.invalidate()
        await session.shutdown()
    }
}
