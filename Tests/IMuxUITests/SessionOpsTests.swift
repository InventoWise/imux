import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// Session operations against a real tmux (the right-click menu of §29).
@Suite("session operations", .serialized, .tmux(.session))
@MainActor
struct SessionOpsTests {
    final class RecordingSink: TerminalSink {
        var fed: [UInt8] = []
        func feed(_ bytes: [UInt8]) { fed.append(contentsOf: bytes) }
        func resize(cols: Int, rows: Int) {}
        var text: String { String(decoding: fed, as: UTF8.self) }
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
            // The reading side must declare UTF-8: for a client that has not declared it, tmux turns every
            // non-ASCII byte into `_` when expanding formats, and "中文标签" would read back as a string of underscores
            // (see the comment on `TabFlowTests.Harness`). Derive from the current environment, do not construct from scratch.
            var env = ProcessInfo.processInfo.environment
            env["LANG"] = "en_US.UTF-8"
            env["LC_ALL"] = "en_US.UTF-8"
            process.environment = env
            let out = Pipe()
            let err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw Failure.command(args: args, status: process.terminationStatus,
                                      stderr: String(decoding: errData, as: UTF8.self)
                                          .trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return String(decoding: outData, as: UTF8.self)
        }

        enum Failure: Error, CustomStringConvertible {
            case command(args: [String], status: Int32, stderr: String)
            var description: String {
                guard case .command(let args, let status, let stderr) = self else { return "" }
                return "tmux \(args.joined(separator: " ")) exit code \(status): \(stderr)"
            }
        }

        /// Teardown goes by the **process table**, not by what tmux says.
        ///
        /// The old implementation only sent `kill-server`, then judged alive/dead by whether the `list-sessions` output contains `$`.
        /// Neither holds: a `-CC` client that is still attached survives `kill-server`,
        /// and a live server with no sessions answers "exit code 0 + empty output", which would be read as
        /// dead, so teardown deleted the socket file and left, orphaning both processes permanently.
        /// For the full chain of evidence see `TmuxSocketReaper`.
        func kill() {
            let survivors = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux)
            if !survivors.isEmpty {
                FileHandle.standardError.write(Data(
                    "[SessionOpsTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }

        func sessionNames() throws -> [String] {
            try cli(["list-sessions", "-F", "#{session_name}"])
                .split(separator: "\n").map(String.init).sorted()
        }
    }

    private func started(_ harness: Harness) async throws -> IMuxSession {
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let first = try #require(session.model.sessions.first)
        try await session.select(sessionID: first.sessionID)
        return session
    }

    // MARK: - Rename

    /// The rename escaping must survive characters users really type (the name table was originally in
    /// `TabFlowTests.renameSurvivesAdversarialNames`, which tested the since-deleted `renameWindow`;
    /// `renameSession` uses the same two layers of escaping, so the table moved here).
    ///
    /// Two layers of danger, two kinds of escaping, neither optional (both settled by measurement):
    /// 1. **Command string parsing**: the command goes into tmux's parser as one line of text, and `"`, `\`,
    ///    `$` inside double quotes have meaning;
    /// 2. **Format expansion**: `rename-session` runs format expansion on the name once more, so `#{...}`
    ///    gets substituted and `#(...)` **executes a shell command**: without the `formatEscape` layer it is
    ///    a remote-execution entry point.
    ///
    /// The names do not contain `.` or `:`: tmux replaces these two characters in session names with `_`,
    /// which is tmux's rule, not an escaping error.
    @Test("Rename survives spaces / quotes / $ / semicolons / Chinese / format injection", arguments: [
        "my build",
        #"he said "hi""#,
        "cost $5",
        "a;b",
        "it's fine",
        "中文标签",
        "#{session_name}",
        "#(echo PWNED)",
        "100% #1",
        // `%` gets its own case: `100% #1` cannot prove `%` safe (there `%` is followed by a space).
        // It goes through format_expand; strftime is on another path (format_expand_time),
        // so `%Y-%m` should survive verbatim: round-trip equality confirms it.
        "%Y-%m",
    ])
    func renameEscapesFormatSyntax(_ name: String) async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "s", "-x", "80", "-y", "24"])
        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }
        let sid = try #require(session.model.selectedSessionID)

        await session.renameSession(sid, to: name)

        let names = try harness.sessionNames()
        #expect(names == [name], "the name was rewritten by tmux: sent [\(name)], read back \(names)")
    }

    @Test("An empty name is ignored and does not wipe the original name")
    func renameIgnoresEmpty() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "keep", "-x", "80", "-y", "24"])
        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }
        let sid = try #require(session.model.selectedSessionID)

        await session.renameSession(sid, to: "   ")

        #expect(try harness.sessionNames() == ["keep"])
    }

    // MARK: - Move to the group of the current directory (changes session_path)

    private func sessionPaths(_ harness: Harness) throws -> [String: String] {
        var paths: [String: String] = [:]
        for line in try harness.cli(["list-sessions", "-F", "#{session_name} #{session_path}"]).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.count == 2 { paths[parts[0]] = parts[1] }
        }
        return paths
    }

    @Test("Changing the start directory of the session being viewed: the group key changes, connection and selection stay put")
    func adoptDirectoryOnAttachedSession() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "home", "-c", "/tmp", "-x", "80", "-y", "24"])
        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }
        let sid = try #require(session.model.selectedSessionID)

        await session.adoptDirectory("/usr", for: sid)

        #expect(try sessionPaths(harness)["home"] == "/usr")
        #expect(session.model.sessions.first { $0.sessionID == sid }?.path == "/usr")
        #expect(session.model.selectedSessionID == sid)
        // The connection is still alive: subsequent commands take effect as usual.
        await session.renameSession(sid, to: "still")
        #expect(try harness.sessionNames() == ["still"])
    }

    /// Running `attach-session -c` on another session would switch the control connection over, so only the attached one is changed.
    @Test("Other sessions are not changed, and the control connection is not switched away")
    func adoptDirectoryIgnoresOtherSession() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "keep", "-c", "/tmp", "-x", "80", "-y", "24"])
        try harness.cli(["new-session", "-d", "-s", "other", "-c", "/tmp", "-x", "80", "-y", "24"])
        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }
        let keep = try #require(session.model.sessions.first { $0.name == "keep" })
        try await session.select(sessionID: keep.sessionID)
        let other = try #require(session.model.sessions.first { $0.name == "other" })

        await session.adoptDirectory("/usr", for: other.sessionID)

        #expect(try sessionPaths(harness)["other"] == "/tmp")
        #expect(session.model.selectedSessionID == keep.sessionID)
    }

    // MARK: - Kick other terminals

    /// This guards the red line of the whole feature: **kick others, never yourself**.
    /// With `detach-client -s <session>` our own control connection would be taken along with them:
    /// the user clicks "Kick other terminals" once and iMux dies first.
    @Test("Kick other terminals: they are gone, we are still alive")
    func detachOthersKeepsUsAlive() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "shared", "-x", "80", "-y", "24"])

        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }
        let sid = try #require(session.model.selectedSessionID)

        // Make "a terminal elsewhere": another control client attached to the same session.
        let other = TmuxControlClient(config: .init(
            tmuxPath: harness.tmux, socketName: harness.socket,
            sessionName: "shared", rows: 24, cols: 80))
        try await other.connect()
        var connected = 0
        for _ in 0..<50 where connected < 2 {
            try await Task.sleep(for: .milliseconds(100))
            connected = try harness.cli(["list-clients", "-t", "shared", "-F", "x"])
                .split(separator: "\n").count
        }
        try #require(connected == 2, "precondition failed: only \(connected) clients")

        await session.detachOtherClients(from: sid)

        var left = 2
        for _ in 0..<50 where left != 1 {
            try await Task.sleep(for: .milliseconds(100))
            left = try harness.cli(["list-clients", "-t", "shared", "-F", "x"])
                .split(separator: "\n").count
        }
        #expect(left == 1, "only ourselves should remain, got \(left) clients")

        // **We are still alive**: this is the other half of the criterion. Looking only at "they are gone",
        // kicking everyone off (including ourselves) would also pass.
        let alive = await session.ownClientName()
        #expect(alive != nil, "we kicked ourselves offline too")
        await other.disconnect()
    }

    @Test("With no other terminals, do nothing")
    func detachOthersIsNoOpWhenAlone() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "alone", "-x", "80", "-y", "24"])
        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }
        let sid = try #require(session.model.selectedSessionID)

        await session.detachOtherClients(from: sid)

        #expect(session.model.notice == nil, "no notice should appear when there is nothing to do")
        #expect(await session.ownClientName() != nil, "we must not be kicked")
    }

    // MARK: - Kill

    /// Kill the one currently connected: move away first, the connection must not drop. The connection itself is already protected by `DetachOnDestroy`;
    /// for why moving first is still kept, see the comment in `IMuxSession.killSession`.
    @Test("Kill the session being viewed: move away first, the connection stays up")
    func killingViewedSessionSwitchesAway() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "aaa", "-x", "80", "-y", "24"])
        try harness.cli(["new-session", "-d", "-s", "bbb", "-x", "80", "-y", "24"])

        let session = try await started(harness)
        let doomed = try #require(session.model.sessions.first { $0.name == "aaa" })
        try await session.select(sessionID: doomed.sessionID)
        defer { session.invalidate(); Task { await session.shutdown() } }

        await session.killSession(doomed.sessionID)

        #expect(try harness.sessionNames() == ["bbb"])
        // The connection is still alive: commands can still be sent and the model is still there.
        #expect(await session.ownClientName() != nil, "the control connection was taken away by the kill")
        #expect(session.model.selectedSessionID != doomed.sessionID,
                "the GUI is still sitting on a session that no longer exists")
    }

    /// The last session gone = the connection necessarily drops. That is **not** an error but the guidance state of §33,
    /// caught by the recovery panel (done in Phase 2).
    @Test("Kill the last session: the state turns into needs-recovery")
    func killingLastSessionSurfacesRecovery() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "only", "-x", "80", "-y", "24"])
        let session = try await started(harness)
        // After the last session is killed the connection dies by itself; first invalidate the epoch synchronously so in-flight tasks
        // do not wake up only after the socket is torn down and touch a connection that no longer exists.
        defer { session.invalidate(); Task { await session.shutdown() } }
        let sid = try #require(session.model.selectedSessionID)

        await session.killSession(sid)

        var recovered = false
        for _ in 0..<60 where !recovered {
            try await Task.sleep(for: .milliseconds(100))
            recovered = RecoveryPrompt(status: session.model.status) != nil
        }
        #expect(recovered, "no recovery entry appeared after killing the last session, got \(session.model.status)")
    }
}
