import Foundation
import TmuxTestSupport
import SwiftTerm
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// End to end: real tmux <-> IMuxSession <-> renderer.
@Suite("attach flow", .serialized, .tmux(.session))
@MainActor
struct AttachFlowTests {
    final class RecordingSink: TerminalSink {
        var fed: [UInt8] = []
        func feed(_ bytes: [UInt8]) { fed.append(contentsOf: bytes) }
        func resize(cols: Int, rows: Int) {}
        var text: String { String(decoding: fed, as: UTF8.self) }
    }

    /// Isolated socket — never touch the user's default server.
    private struct Harness {
        let socket: String
        let tmux: String

        init() throws {
            socket = "imux-ui-\(UUID().uuidString.prefix(8))"
            tmux = try TmuxDiscovery.find().path
        }

        /// Throws on non-zero exit and carries stderr along — see the comment on `EpisodeTests.Harness.cli`
        /// for the reason (a harness that swallows exit codes lets a test silently run on a broken premise).
        @discardableResult
        func cli(_ args: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmux)
            process.arguments = ["-L", socket] + args
            let out = Pipe()
            let err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            // Read stdout clean before waitUntilExit, otherwise large output fills the pipe and deadlocks.
            // For the mirror-image deadlock boundary on the stderr side see the comment on `EpisodeTests.Harness.cli`.
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw Failure.command(
                    args: args, status: process.terminationStatus,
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

        /// Teardown is judged by the **process table**, not by tmux's replies.
        ///
        /// The old implementation only sent `kill-server`, then judged alive/dead by "whether the output of `list-sessions` contains `$`".
        /// Neither holds: a still-attached `-CC` client survives `kill-server`,
        /// and a live server with no sessions replies "exit code 0 + empty output", which was read as
        /// dead — so teardown deleted the socket file and left, permanently orphaning two processes.
        /// See `TmuxSocketReaper` for the full chain of evidence.
        func kill() {
            let survivors = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux)
            if !survivors.isEmpty {
                FileHandle.standardError.write(Data(
                    "[AttachFlowTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }
    }

    /// Full chain: real tmux → IMuxSession → **the production binding line** → the character buffer of a real TerminalView.
    /// Existing tests all use a RecordingSink they hold themselves, skipping the production binding,
    /// so the defect "the UI fills the window but is completely blank" was never seen by any test.
    @Test("the rebuilt screen is visible on a real TerminalView")
    func realTerminalViewShowsRestoredScreen() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "80", "-y", "24"])
        try harness.cli(["send-keys", "-t", "%0", "echo VISIBLE_ON_SCREEN", "Enter"])
        try await Task.sleep(for: .milliseconds(700))

        var options = TerminalOptions.default
        options.cols = 80
        options.rows = 24
        options.regionalIndicatorWidth = .narrow
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 480),
                                font: nil, options: options)

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        // Identical to IMuxTerminalView.makeNSView: hand over a temporary object, do not hold it ourselves.
        session.bind(sink: TerminalViewSink(view: view))
        try await session.start()
        let first = try #require(session.model.sessions.first)
        try await session.select(sessionID: first.sessionID)

        let terminal = view.getTerminal()
        let screen = (0..<terminal.rows)
            .compactMap { terminal.getLine(row: $0)?.translateToString() }
            .joined(separator: "\n")
        #expect(screen.contains("VISIBLE_ON_SCREEN"),
                "The terminal buffer has none of the rebuilt content — what the user sees is all black")
        await session.shutdown()
    }

    /// After switching away and back, the screen must be the current session's and must not retain the previous one's content.
    /// This is the place most likely to regress in Phase 1.
    ///
    /// **The switch goes through the production pair of entry points**: `reveal` (sidebar click) + `select(sessionID:)`
    /// (`RootView`'s `.task(id: selectedSessionID)`). `reveal` first writes the
    /// (session, window) pair, and only then `select(sessionID:)` starts beta's episode.
    @Test("switching back and forth between two sessions, each screen is correct")
    func switchingBetweenSessionsRebuildsCorrectly() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "alpha", "-x", "80", "-y", "24"])
        try harness.cli(["new-session", "-d", "-s", "beta", "-x", "80", "-y", "24"])
        try harness.cli(["send-keys", "-t", "alpha", "echo IN_ALPHA", "Enter"])
        try harness.cli(["send-keys", "-t", "beta", "echo IN_BETA", "Enter"])
        try await Task.sleep(for: .milliseconds(800))

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()

        let alpha = try #require(session.model.sessions.first { $0.name == "alpha" })
        let beta = try #require(session.model.sessions.first { $0.name == "beta" })

        // Use a clean sink for each switch, simulating "what this screen should be".
        let alphaSink = RecordingSink()
        session.bind(sink: alphaSink)
        session.reveal(sessionID: alpha.sessionID)
        try await session.select(sessionID: alpha.sessionID)
        #expect(alphaSink.text.contains("IN_ALPHA"))
        #expect(!alphaSink.text.contains("IN_BETA"), "beta's content leaked into alpha's screen")

        let betaSink = RecordingSink()
        session.bind(sink: betaSink)
        session.reveal(sessionID: beta.sessionID)
        try await session.select(sessionID: beta.sessionID)
        #expect(betaSink.text.contains("IN_BETA"))
        #expect(!betaSink.text.contains("IN_ALPHA"), "alpha's content leaked into beta's screen")
        // The rebuild must start with RIS: mode state such as the keyboard protocol cannot be restored by capture (§15.3);
        // without clearing, the previous session's kitty state is carried over (T7 measured: `9;5u` residue).
        #expect(betaSink.fed.starts(with: Array("\u{1B}c".utf8)),
                "The rebuild does not start with RIS, the previous session's keyboard protocol state would leak over")

        await session.shutdown()
    }
}
