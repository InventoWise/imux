import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// Pane status subscription (`PaneStatusSubscription`): when a window has automatic-rename off, command changes have
/// no `%window-renamed`, and an `@imux_exit` write has no event at all, so the sidebar used to wait for the 3-second timed refresh.
/// Isolated socket `imux-ui-*`.
@Suite("pane status subscription", .serialized, .tmux(.session))
@MainActor
struct PaneStatusSubscriptionTests {
    final class RecordingSink: TerminalSink {
        var fed: [UInt8] = []
        func feed(_ bytes: [UInt8]) { fed.append(contentsOf: bytes) }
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
            let err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            // Read stdout clean before waitUntilExit, otherwise large output fills the pipe and deadlocks (same as TabFlowTests).
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw Failure(message: "tmux \(args.joined(separator: " ")) exit code "
                    + "\(process.terminationStatus)：\(String(decoding: errData, as: UTF8.self))")
            }
            return String(decoding: outData, as: UTF8.self)
        }

        struct Failure: Error, CustomStringConvertible {
            let message: String
            var description: String { message }
        }

        func kill() {
            let survivors = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux)
            if !survivors.isEmpty {
                FileHandle.standardError.write(Data(
                    "[PaneStatusSubscriptionTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }
    }

    /// Arrival uses polling; returns the time from the call until the condition holds, nil on timeout.
    private func timeUntil(_ bound: Duration = .seconds(10), _ condition: () -> Bool) async -> Duration? {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < bound {
            if condition() { return ContinuousClock.now - start }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    private func command(of paneID: String, in session: IMuxSession) -> String? {
        session.model.snapshot?.panes.first { $0.paneID == paneID }?.currentCommand
    }

    /// Each session goes back and forth three times (shell → sleep → shell), 12 samples in total. The subscription itself is <=1s (waiting for the next tick),
    /// the cap is set to 2s to leave headroom for load: 1.67s was measured at a load average of 107, so a 1.5s cap would go red at random.
    /// Without the subscription only the 3-second timed refresh remains, a single sample happens to be <=2s about 2/3 of the time, all 12 hitting is about 0.8%;
    /// with the subscription line removed this test fails reliably (verified).
    @Test("window with automatic-rename off: foreground command changes of the current and background sessions both enter the model within 2s")
    func commandChangeReachesModelWithoutRenameEvent() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        // `-n` turns off the window-level automatic-rename, the same situation as a command-notebook launch or a name the user started by hand.
        try harness.cli(["new-session", "-d", "-s", "a", "-n", "fixedA"])
        try harness.cli(["new-session", "-d", "-s", "b", "-n", "fixedB"])
        for target in ["a:", "b:"] {
            let rename = try harness.cli(["show-options", "-wv", "-t", target, "automatic-rename"])
            try #require(rename.trimmingCharacters(in: .whitespacesAndNewlines) == "off")
        }
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        defer { session.invalidate() }
        session.bind(sink: RecordingSink())
        try await session.start()
        let a = try #require(session.model.sessions.first { $0.name == "a" }?.sessionID)
        session.reveal(sessionID: a)
        try await session.select(sessionID: a)

        func pane(_ target: String) throws -> String {
            try harness.cli(["list-panes", "-t", target, "-F", "#{pane_id}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let panes = [("current a", try pane("a:")), ("background b", try pane("b:"))]
        // The first command name after the shell starts lands first, so the "change" below has a clear starting point.
        for (_, id) in panes {
            #expect(await timeUntil { self.command(of: id, in: session).map { $0 != "sleep" && !$0.isEmpty } ?? false } != nil)
        }

        var samples: [String] = []
        for round in 1...3 {
            for (label, id) in panes {
                try harness.cli(["send-keys", "-t", id, "sleep 30", "Enter"])
                let started = await timeUntil { self.command(of: id, in: session) == "sleep" }
                // The subscription is compared by the server once per second: a command that does not live through a tick is invisible to the subscription (the value is shell before and after),
                // and if it happens to be seen by the timed refresh, the "exit" waits for the next timed refresh (measured 2.9s).
                // So let the command span at least one tick before stopping — the foreground programs users care about are all longer than this.
                try await Task.sleep(for: .milliseconds(1200))
                try harness.cli(["send-keys", "-t", id, "C-c"])
                let ended = await timeUntil { self.command(of: id, in: session).map { $0 != "sleep" } ?? false }
                samples.append("\(label)#\(round) start \(started.map { "\($0)" } ?? "timeout") stop \(ended.map { "\($0)" } ?? "timeout")")
                for (what, latency) in [("start", started), ("exit", ended)] {
                    let latency = try #require(latency, "\(label) round \(round) \(what): did not enter the model within 10 seconds")
                    #expect(latency <= .milliseconds(2000), "\(label) round \(round) \(what) took \(latency)")
                }
            }
        }
        FileHandle.standardError.write(Data("[PaneStatusSubscriptionTests] \(samples.joined(separator: "; "))\n".utf8))
        await session.shutdown()
    }

    /// A pane of the background session writes failing exit codes ten times in a row. The 2s cap is for the same reason as above; without the subscription only the 3-second timed refresh remains,
    /// all ten <=2s is about (2/3)^10 ≈ 1.7%;
    /// with `#{@imux_exit}` removed from the format this test fails (verified).
    @Test("background session writes @imux_exit: the failure marker appears within 2s")
    func exitCodeReachesHealthWithinTick() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "a"])
        try harness.cli(["new-session", "-d", "-s", "b"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        defer { session.invalidate() }
        session.bind(sink: RecordingSink())
        try await session.start()
        let a = try #require(session.model.sessions.first { $0.name == "a" }?.sessionID)
        let b = try #require(session.model.sessions.first { $0.name == "b" }?.sessionID)
        session.reveal(sessionID: a)
        try await session.select(sessionID: a)
        let pane = try harness.cli(["list-panes", "-t", b, "-F", "#{pane_id}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // b's pane first enters a snapshot to establish the baseline (an exit code seen for the first time does not count as a new event).
        #expect(await timeUntil { session.model.snapshot?.panes.contains { $0.paneID == pane } ?? false } != nil)

        var samples: [String] = []
        for code in 1...10 {
            let value = "\(code):\(Int(Date().timeIntervalSince1970))"
            try harness.cli(["set-option", "-p", "-t", pane, "@imux_exit", value])
            let latency = await timeUntil {
                if case .failed(let c, _)? = session.health.status(for: b) { return c == code }
                return false
            }
            samples.append("exit code \(code) \(latency.map { "\($0)" } ?? "timeout")")
            let measured = try #require(latency, "exit code \(code): the failure marker did not appear within 10 seconds")
            #expect(measured <= .milliseconds(2000), "exit code \(code) took \(measured)")
        }
        FileHandle.standardError.write(Data("[PaneStatusSubscriptionTests] \(samples.joined(separator: "; "))\n".utf8))
        await session.shutdown()
    }

    /// The error flag in the subscription format itself: a pure control-mode client (`tmux -C`, a pipe suffices) sends the production
    /// `PaneStatusSubscription.command`, and after the background session's `cat` prints an error line, in the value pushed over that pane
    /// goes from `cat::0` to `cat::1`. The whole-chain test below cannot tell "the subscription pushed it" from "the 3-second timed refresh happened to catch it"
    /// (with the flag removed that one stays green about half the time), so this half, the subscription, is proven deterministically here.
    /// With the error flag removed from the subscription format this test fails.
    @Test("the subscription value carries the error flag: goes from 0 to 1 after a background program prints an error line")
    func subscriptionValueCarriesErrorFlag() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "a"])
        try harness.cli(["new-session", "-d", "-s", "b", "cat"])
        let pane = try harness.cli(["list-panes", "-t", "b", "-F", "#{pane_id}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: harness.tmux)
        process.arguments = ["-L", harness.socket, "-C", "attach-session", "-t", "a"]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        let received = Received()
        output.fileHandleForReading.readabilityHandler = { handle in
            received.append(handle.availableData)
        }
        try process.run()
        defer {
            output.fileHandleForReading.readabilityHandler = nil
            try? input.fileHandleForWriting.close()
            process.terminate()
        }
        input.fileHandleForWriting.write(Data((PaneStatusSubscription.command + "\n").utf8))

        #expect(await timeUntil { received.text.contains("\(pane)=cat::0 ") } != nil,
                "the subscription did not push the baseline value: \(received.text)")
        try harness.cli(["send-keys", "-t", pane, "[ERROR] [Startup] boom", "Enter"])
        #expect(await timeUntil(.seconds(3)) { received.text.contains("\(pane)=cat::1 ") } != nil,
                "the subscription value did not become 1 after the error line appeared: \(received.text)")
    }

    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ chunk: Data) { lock.withLock { data.append(chunk) } }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }

    /// The whole chain where a program running in a background session prints an `[ERROR]` line (the kind of api in the screenshot: the program did not exit):
    /// the `list-panes` format wrapped in double quotes inside the control connection can hand the regex to the server as is (the snapshot's `errorVisible` becomes true)
    /// → state machine → `health` read by the sidebar. The subscription was measured to arrive in 0.05–0.87s.
    @Test("a program running in a background session prints an error line: the running-error marker appears within 2s")
    func errorOutputReachesHealthWithinTick() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "a"])
        // `cat` reads terminal input and prints it back unchanged: one send-keys line makes the "running program" print it, with the moment under the test's control.
        try harness.cli(["new-session", "-d", "-s", "b", "cat"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        defer { session.invalidate() }
        session.bind(sink: RecordingSink())
        try await session.start()
        let a = try #require(session.model.sessions.first { $0.name == "a" }?.sessionID)
        let b = try #require(session.model.sessions.first { $0.name == "b" }?.sessionID)
        session.reveal(sessionID: a)
        try await session.select(sessionID: a)
        let pane = try harness.cli(["list-panes", "-t", b, "-F", "#{pane_id}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        func errorVisible() -> Bool? {
            session.model.snapshot?.panes.first { $0.paneID == pane }?.errorVisible
        }

        var samples: [String] = []
        for round in 1...5 {
            // Each round uses a cat with a clean screen and clears the previous round's marker: the state machine marks only on "none → some".
            try harness.cli(["respawn-pane", "-k", "-t", pane, "cat"])
            session.health.markViewing(b)
            #expect(await timeUntil { errorVisible() == false } != nil, "round \(round): the screen was not cleared")
            // Seeing "none" in the snapshot may come from the 3-second timed refresh, and the server's subscription has not compared this moment yet:
            // if clearing the screen and printing the error land in the same per-second tick, the value is 1 before and after and no notification is pushed (measured 2.96s for one round).
            // How long to wait is chosen at random: with a fixed 1.1s each round locks phase with the 3-second timed refresh, and even with the subscription removed it is a steady 1.8s, so the subscription cannot be detected.
            try await Task.sleep(for: .milliseconds(Int.random(in: 1100...2900)))
            try harness.cli(["send-keys", "-t", pane, "[ERROR] [Startup] round \(round)", "Enter"])
            let latency = await timeUntil {
                if case .errorOutput(let command, _)? = session.health.status(for: b) { return command == "cat" }
                return false
            }
            samples.append("round \(round) \(latency.map { "\($0)" } ?? "timeout")")
            let measured = try #require(latency, "round \(round): the running-error marker did not appear within 10 seconds")
            #expect(measured <= .milliseconds(2000), "round \(round) took \(measured)")
            #expect(errorVisible() == true)
        }
        FileHandle.standardError.write(Data("[PaneStatusSubscriptionTests] \(samples.joined(separator: "; "))\n".utf8))
        await session.shutdown()
    }

    /// The user's actual way of trying: in the session being **watched** run a command that "errors after a few seconds", and switch to another session right away.
    /// A pane that has been viewed had its stream closed by iMux (`refresh-client -A '%pane:off'`), and after switching away the server still reads its output
    /// (measured: marked within 2.6s of switching away, `sleep 3` in the command).
    @Test("start a command in the watched session and it errors only after switching away: the running-error marker appears")
    func errorAfterSwitchingAway() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "a"])
        try harness.cli(["new-session", "-d", "-s", "b"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        defer { session.invalidate() }
        session.bind(sink: RecordingSink())
        try await session.start()
        let a = try #require(session.model.sessions.first { $0.name == "a" }?.sessionID)
        let b = try #require(session.model.sessions.first { $0.name == "b" }?.sessionID)
        session.reveal(sessionID: b)
        try await session.select(sessionID: b)
        let pane = try harness.cli(["list-panes", "-t", b, "-F", "#{pane_id}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try await Task.sleep(for: .seconds(1))
        try harness.cli(["send-keys", "-t", pane, "sleep 3; printf '[ERROR] [Startup] demo\\n'; sleep 600", "Enter"])
        try await Task.sleep(for: .milliseconds(500))
        session.reveal(sessionID: a)
        try await session.select(sessionID: a)
        let latency = await timeUntil {
            if case .errorOutput? = session.health.status(for: b) { return true }
            return false
        }
        #expect(latency != nil)
        await session.shutdown()
    }

    /// The error regex is written twice (tmux's POSIX ERE, iMux's ICU), compared sample by sample: both sides judge the same line the same way.
    @Test("error regex: tmux's #{C/r:} and iMux's line-by-line match judge consistently")
    func errorPatternsAgree() throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "a", "cat"])
        let pane = try harness.cli(["list-panes", "-t", "a", "-F", "#{pane_id}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let samples = [
            "[ERROR] [Startup][migrations] refusing", "[12:00:00.000] ERROR (api): boom", "ERROR: x",
            "FATAL x", "TypeError: x is undefined", "panic: runtime error", "Traceback (most recent call last):",
            "[WARNING] [telephony] found", "[INFO] no ERROR here", "0 errors", "2026-11-02 ERRORS",
            "error: lowercase", "  [ERROR] indented",
        ]
        for line in samples {
            try harness.cli(["respawn-pane", "-k", "-t", pane, "cat"])
            try harness.cli(["send-keys", "-t", pane, "-l", line])
            try harness.cli(["send-keys", "-t", pane, "Enter"])
            Thread.sleep(forTimeInterval: 0.2)
            let tmux = try harness.cli(["display", "-p", "-t", pane, PaneErrorOutput.format])
                .trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            #expect(tmux == !PaneErrorOutput.errorRows(in: [line]).isEmpty, "\"\(line)\" tmux=\(tmux)")
        }
    }

    /// A missed report measured by the user: in the same pane the old error is still on screen and another one comes below — the flag stays 1.
    /// Relies on the `capture-pane` after the 3-second timed refresh (`scanErrorLines`): the cap = one refresh period + headroom.
    /// With `scanErrorLines` removed from the refresh loop this test fails.
    @Test("the old error is still on screen and another comes below: the running-error marker appears again")
    func secondErrorWhileFirstStillOnScreen() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "a"])
        try harness.cli(["new-session", "-d", "-s", "b", "cat"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        defer { session.invalidate() }
        session.bind(sink: RecordingSink())
        try await session.start()
        let a = try #require(session.model.sessions.first { $0.name == "a" }?.sessionID)
        let b = try #require(session.model.sessions.first { $0.name == "b" }?.sessionID)
        session.reveal(sessionID: a)
        try await session.select(sessionID: a)
        let pane = try harness.cli(["list-panes", "-t", b, "-F", "#{pane_id}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        func marked() -> Bool {
            if case .errorOutput? = session.health.status(for: b) { return true }
            return false
        }
        #expect(await timeUntil { session.model.snapshot?.panes.contains { $0.paneID == pane } ?? false } != nil)
        try harness.cli(["send-keys", "-t", pane, "[ERROR] first", "Enter"])
        #expect(await timeUntil { marked() } != nil, "the first error was not marked")
        // The user has seen it: clear. Wait a scan round so the first one is recorded into the baseline.
        session.health.markViewing(b)
        try await Task.sleep(for: .seconds(4))
        #expect(!marked(), "the old error was marked again")
        try harness.cli(["send-keys", "-t", pane, "ok", "Enter"])
        try harness.cli(["send-keys", "-t", pane, "[ERROR] second", "Enter"])
        let latency = await timeUntil { marked() }
        FileHandle.standardError.write(Data("[PaneStatusSubscriptionTests] second error \(latency.map { "\($0)" } ?? "timeout")\n".utf8))
        let measured = try #require(latency, "the second error was not marked within 10 seconds")
        #expect(measured <= .milliseconds(4500))
        await session.shutdown()
    }
}

