import Foundation
import Testing
@testable import TmuxCore

extension IntegrationSuite {
    /// Uses a final class rather than a struct: it needs deinit for teardown.
    /// For both, Swift Testing creates a new instance per test.
    ///
    /// Delivery of `%output` events is guarded by `PaneRenderTests.liveOutputRendersFromControlMode` (end to end to the screen);
    /// the server staying alive after disconnect (§34) is guarded by "repeated disconnect is idempotent" in `TeardownTests`.
    @Suite("ControlClient integration")
    final class ControlClientTests {
        let harness: TmuxHarness

        init() throws {
            harness = try TmuxHarness()
            try harness.makeSession()
        }

        deinit { harness.kill() }

        private func makeClient() -> TmuxControlClient {
            TmuxControlClient(config: .init(
                tmuxPath: harness.tmuxPath,
                socketName: harness.socketName,
                sessionName: harness.sessionName,
                rows: 24, cols: 80))
        }

        @Test("Connect and run a command")
        func connectsAndRunsCommand() async throws {
            let client = makeClient()
            try await client.connect()
            defer { Task { await client.disconnect() } }

            let response = try await client.run(
                "list-panes -a -F \"#{pane_id}|#{pane_width}x#{pane_height}\"")
            #expect(!response.isError)
            // // Use #require rather than asserting count first and then indexing: a failed #expect doesn't stop execution,
            // // and continuing to index an empty array would crash the test instead of reporting an error, hiding the real cause.
            let first = try #require(response.lines.first,
                                     "list-panes produced no output — check whether lines starting with % inside the block are misjudged as notifications")
            #expect(response.lines.count == 1)
            #expect(first.hasPrefix("%"), "should return a pane id, got: \(first)")
            #expect(first.hasSuffix("|80x24"), "got: \(first)")
        }

        @Test("A command error doesn't throw but is marked isError")
        func reportsCommandErrorWithoutThrowing() async throws {
            let client = makeClient()
            try await client.connect()
            defer { Task { await client.disconnect() } }

            let response = try await client.run("definitely-not-a-command")
            #expect(response.isError)
            #expect(response.text.contains("unknown command"), "got: \(response.text)")
        }

        @Test("Pipelined commands are all resolved in order")
        func pipelinedCommandsAllResolve() async throws {
            let client = makeClient()
            try await client.connect()
            defer { Task { await client.disconnect() } }

            async let a = client.run("display-message -p a")
            async let b = client.run("display-message -p b")
            async let c = client.run("display-message -p c")
            let results = try await [a, b, c]
            #expect(results.map(\.text) == ["a", "b", "c"])
        }

        @Test("The snapshot is correct after an external change")
        func fetchesSnapshotAfterExternalChanges() async throws {
            try harness.cli(["new-window", "-a", "-t", "\(harness.sessionName):{end}"])
            try harness.cli(["split-window", "-h", "-t", harness.sessionName])

            let client = makeClient()
            try await client.connect()
            defer { Task { await client.disconnect() } }

            let snapshot = try await TmuxSnapshot.fetch(using: client)
            #expect(snapshot.sessions.count == 1)
            #expect(snapshot.windows.count == 2)
            #expect(snapshot.panes.count == 3)

            let active = try #require(snapshot.windows.first { $0.isActive })
            #expect(snapshot.panes(inWindow: active.windowID).count == 2)
            // // An empty saved_cursor field must not make parsing fail — a successful full parse verifies exactly that.
            #expect(snapshot.panes.allSatisfy { $0.width > 0 && $0.height > 0 })
        }

        /// Newlines in user text become `\n` through `shellEscape`, and tmux restores them to real newlines inside double quotes:
        /// the content arrives as is, the command is still one line, and the replies after it don't get out of step.
        @Test("Escaped multi-line text arrives as is, replies don't get out of step")
        func escapedLineBreaksRoundTripWithoutMisalignment() async throws {
            let client = makeClient()
            try await client.connect()
            defer { Task { await client.disconnect() } }

            let text = "first\nsecond\r\nthird"
            let set = try await client.run(
                "set-buffer -b imux-test -- \"\(TmuxInput.shellEscape(text))\"")
            #expect(!set.isError, "got: \(set.text)")
            let shown = try await client.run("show-buffer -b imux-test")
            // // The trailing \r is gone when read back: the line decoder strips all trailing CRs (1b8aac2 — the macOS PTY delivers 1024 bytes at a time,
            // // ONLCR adds an extra CR across segments, and stripping only one would miss %end and time out the whole connection). A trailing CR can't tell
            // // whether the PTY added it or the user wrote it, so all are stripped; content in the middle of a line and the alignment of later replies are unaffected.
            #expect(shown.lines == ["first", "second", "third"], "got: \(shown.lines)")
            let next = try await client.run("display-message -p aligned")
            #expect(next.text == "aligned")
        }

        /// When the server is stuck (simulated here with SIGSTOP), `run` must not hang forever: the queue declares it dead within the time limit,
        /// the event stream ends with a reason, and the holder shows "disconnected" and offers a reconnect entry.
        @Test("When the server is stuck commands fail within the time limit, and the event stream ends with a reason")
        func frozenServerFailsCommandsWithinTimeout() async throws {
            let pid = try #require(Int32(try harness.cli(["display-message", "-p", "#{pid}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)))
            let client = TmuxControlClient(config: .init(
                tmuxPath: harness.tmuxPath, socketName: harness.socketName,
                sessionName: harness.sessionName, rows: 24, cols: 80,
                commandTimeout: .milliseconds(500)))
            try await client.connect()
            let exitReason = Task { () -> String? in
                for await message in client.events {
                    if case .exit(let reason) = message { return reason }
                }
                return nil
            }
            kill(pid, SIGSTOP)
            // // Resume first and then hand to the harness for cleanup: a stopped server would hang kill-server.
            defer { kill(pid, SIGCONT) }

            let started = ContinuousClock.now
            do {
                _ = try await client.run("display-message -p frozen")
                Issue.record("a command should get no reply while the server is stopped")
            } catch {
                #expect(error as? TmuxCommandQueue.QueueError == .timedOut)
            }
            #expect(ContinuousClock.now - started < .seconds(5))
            let reason = await exitReason.value
            #expect(reason == TmuxControlClient.stallExitReason, "got: \(String(describing: reason))")
        }

        /// The handshake timeout must really return at 5 seconds. With an old server + new client `-CC attach` neither speaks nor exits
        /// (measured with a 3.3a server + 3.6a client), and this is the stretch where users wait idly on "connecting". Earlier, after the timeout
        /// child task threw, the task group still waited for that handshake `send` to end, and `send` doesn't respond to cancellation,
        /// so it actually dragged to the command queue's 10-second timeout (measured 10.7 seconds). Here SIGSTOP produces the same "no reply",
        /// and commandTimeout is kept at the default 10 seconds, so the two behaviors can be told apart.
        @Test("When the server doesn't reply the handshake returns at the 5-second timeout, leaving no tmux client process")
        func handshakeTimesOutOnSchedule() async throws {
            let pid = try #require(Int32(try harness.cli(["display-message", "-p", "#{pid}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)))
            kill(pid, SIGSTOP)
            defer { kill(pid, SIGCONT) }

            let client = makeClient()
            let started = ContinuousClock.now
            do {
                try await client.connect()
                Issue.record("the handshake should not succeed while the server is stopped")
            } catch {
                #expect(error as? TmuxControlClient.ClientError == .handshakeTimeout,
                        "got: \(error)")
            }
            let elapsed = ContinuousClock.now - started
            #expect(elapsed >= .seconds(5) && elapsed < .seconds(6), "got: \(elapsed)")

            // // connect tore down the transport itself: the spawned `tmux -CC attach` client has exited.
            let deadline = ContinuousClock.now + .seconds(2)
            var leftover = controlClientPIDs()
            while !leftover.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                leftover = controlClientPIDs()
            }
            #expect(leftover.isEmpty, "leftover -CC clients: \(leftover)")
        }

        /// `tmux -L <socket> -CC` clients on this test's socket. Filtered by the full socket name, doesn't touch other servers.
        private func controlClientPIDs() -> [String] {
            let pgrep = Process()
            pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            pgrep.arguments = ["-f", "tmux -L \(harness.socketName) -CC"]
            let out = Pipe()
            pgrep.standardOutput = out
            guard (try? pgrep.run()) != nil else { return ["pgrep failed to start"] }
            pgrep.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .split(separator: "\n").map(String.init)
        }
    }
}
