import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// Kernel process event acceleration layer (`PaneProcessWatcher`): real tmux, isolated socket `imux-ui-*`.
/// Only the real-time layer is started (`startWatcher`), not the 10-second scan: only it writes `foregroundByPane`,
/// so "the value changed" proves the listener wrote it; with `watcher.sync` in `CommandObserver` removed every test in this file fails (verified).
@Suite("pane process event listening", .serialized, .tmux(.commandBook))
@MainActor
struct PaneProcessWatcherTests {
    final class RecordingSink: TerminalSink {
        func feed(_ bytes: [UInt8]) {}
        func resize(cols: Int, rows: Int) {}
    }

    private struct Harness {
        let socket: String
        let tmux: String

        init() throws {
            socket = "imux-ui-\(UUID().uuidString.prefix(8))"
            tmux = try TmuxDiscovery.find().path
        }

        @discardableResult
        func cli(_ args: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmux)
            process.arguments = ["-L", socket] + args
            var env = ProcessInfo.processInfo.environment
            env["LANG"] = "en_US.UTF-8"
            env["LC_ALL"] = "en_US.UTF-8"
            process.environment = env
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }

        func pane(_ target: String) throws -> String {
            try cli(["list-panes", "-t", target, "-F", "#{pane_id}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func kill() {
            let survivors = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux)
            if !survivors.isEmpty {
                FileHandle.standardError.write(Data(
                    "[PaneProcessWatcherTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }
    }

    /// Detection measured at about 30–35ms (coalescing window 30ms). The 500ms cap leaves headroom for load; the format subscription waits for the per-second tick,
    /// but the `foregroundByPane` asserted here is never written by the subscription, so the cap does not have to discriminate.
    private static let bound: Duration = .milliseconds(500)

    private func timeUntil(_ bound: Duration = .seconds(5), _ condition: () -> Bool) async -> Duration? {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < bound {
            if condition() { return ContinuousClock.now - start }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    @MainActor private struct Fixture {
        let harness: Harness
        let session: IMuxSession
        let observer: CommandObserver
        var processes: PaneProcesses { observer.paneProcesses }
    }

    /// Two sessions, both named with `-n` (automatic-rename off, no rename event to borrow); watching a.
    private func connect() async throws -> Fixture {
        let harness = try Harness()
        try harness.cli(["new-session", "-d", "-s", "a", "-n", "fixedA"])
        try harness.cli(["new-session", "-d", "-s", "b", "-n", "fixedB"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let a = try #require(session.model.sessions.first { $0.name == "a" }?.sessionID)
        session.reveal(sessionID: a)
        try await session.select(sessionID: a)
        let observer = CommandObserver(store: CommandBookStore(), model: session.model, bootTime: { nil })
        observer.startWatcher()
        return Fixture(harness: harness, session: session, observer: observer)
    }

    private func finish(_ f: Fixture) async {
        f.observer.stop()
        f.session.invalidate()
        await f.session.shutdown()
        f.harness.kill()
    }

    /// Foreground program in and out: the background session and the session being viewed are both within 500ms (measured about 35ms).
    @Test("foreground program start and exit: current and background sessions both enter PaneProcesses within 500ms")
    func foregroundChangeIsPushed() async throws {
        let f = try await connect()
        var samples: [String] = []
        do {
            for (label, target) in [("background b", "b:"), ("current a", "a:")] {
                let pane = try f.harness.pane(target)
                // Starting point: the full recompute after sync gives the shell's own name.
                let shellName = try #require(await timeUntil { f.processes.foregroundByPane[pane] != nil }
                    .flatMap { _ in f.processes.foregroundByPane[pane] })
                for round in 1...3 {
                    try f.harness.cli(["send-keys", "-t", pane, "sleep 30", "Enter"])
                    let started = await timeUntil { f.processes.foregroundByPane[pane] == "sleep" }
                    try f.harness.cli(["send-keys", "-t", pane, "C-c"])
                    let ended = await timeUntil { f.processes.foregroundByPane[pane] == shellName }
                    samples.append("\(label)#\(round) start \(started.map { "\($0)" } ?? "timeout") stop \(ended.map { "\($0)" } ?? "timeout")")
                    for (what, latency) in [("start", started), ("exit", ended)] {
                        let latency = try #require(latency, "\(label) round \(round) \(what): did not enter PaneProcesses within 5 seconds")
                        #expect(latency <= Self.bound, "\(label) round \(round) \(what) took \(latency)")
                    }
                }
            }
        } catch {
            await finish(f)
            throw error
        }
        FileHandle.standardError.write(Data("[PaneProcessWatcherTests] \(samples.joined(separator: "; "))\n".utf8))
        await finish(f)
    }

    /// Script wrapper: the foreground is sh (bash on macOS, and tmux also reports only bash), what is really running is in the process tree.
    /// Icon classification relies on `descendants` to recognize it, and this one used to wait for the 10-second scan.
    @Test("script wrapper sh -c 'tail -f …': the descendant process enters PaneProcesses within 500ms, icon classified as monitor")
    func wrappedScriptIsClassifiedFromDescendants() async throws {
        let f = try await connect()
        do {
            let pane = try f.harness.pane("b:")
            _ = await timeUntil { f.processes.foregroundByPane[pane] != nil }
            try f.harness.cli(["send-keys", "-t", pane, "sh -c 'tail -f /dev/null; true'", "Enter"])
            let latency = await timeUntil {
                ProcessCategory.classify(command: f.processes.command(of: pane, fallback: nil),
                                         descendants: f.processes.names(of: pane)) == .monitor
            }
            let measured = try #require(latency, "tail was not recognized within 5 seconds; descendants: \(f.processes.names(of: pane))")
            #expect(measured <= Self.bound, "took \(measured)")
            #expect(f.processes.names(of: pane).contains("tail"))
            FileHandle.standardError.write(Data("[PaneProcessWatcherTests] script wrapper \(measured)\n".utf8))
            try f.harness.cli(["send-keys", "-t", pane, "C-c"])
        } catch {
            await finish(f)
            throw error
        }
        await finish(f)
    }

    /// Job control only changes the foreground process group, without fork, exec or exit: relies on the `.signal` event (SIGTSTP / SIGCONT).
    /// With `.signal` removed, suspend / resume were measured to take about 0.98s to catch up (the format subscription pushes a snapshot, `sync` full recompute backs it up), and this test fails.
    @Test("Ctrl-Z suspend and fg resume: the foreground catches up within 500ms")
    func jobControlIsPushed() async throws {
        let f = try await connect()
        do {
            let pane = try f.harness.pane("b:")
            let shellName = try #require(await timeUntil { f.processes.foregroundByPane[pane] != nil }
                .flatMap { _ in f.processes.foregroundByPane[pane] })
            try f.harness.cli(["send-keys", "-t", pane, "sleep 30", "Enter"])
            #expect(await timeUntil { f.processes.foregroundByPane[pane] == "sleep" } != nil)
            try f.harness.cli(["send-keys", "-t", pane, "C-z"])
            let suspended = await timeUntil { f.processes.foregroundByPane[pane] == shellName }
            let s = try #require(suspended, "the foreground did not return to the shell within 5 seconds after Ctrl-Z")
            #expect(s <= Self.bound, "suspend took \(s)")
            try f.harness.cli(["send-keys", "-t", pane, "fg", "Enter"])
            let resumed = await timeUntil { f.processes.foregroundByPane[pane] == "sleep" }
            let r = try #require(resumed, "the foreground did not return to sleep within 5 seconds after fg")
            #expect(r <= Self.bound, "resume took \(r)")
            FileHandle.standardError.write(Data("[PaneProcessWatcherTests] suspend \(s) resume \(r)\n".utf8))
            try f.harness.cli(["send-keys", "-t", pane, "C-c"])
        } catch {
            await finish(f)
            throw error
        }
        await finish(f)
    }
}
