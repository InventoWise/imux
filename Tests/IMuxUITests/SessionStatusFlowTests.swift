import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// Sidebar session status (spec 2026-10-16 §5): a pane in a background session writes `@imux_exit`,
/// the periodic snapshot (3 seconds) reads it as a "failed" mark, which clears after switching to it. Isolated socket `imux-ui-*`.
@Suite("session status marks", .serialized, .tmux(.session))
@MainActor
struct SessionStatusFlowTests {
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
            // Read stdout to the end before waitUntilExit, otherwise large output fills the pipe and deadlocks (same as TabFlowTests).
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw Failure(message: "tmux \(args.joined(separator: " ")) exit code "
                    + "\(process.terminationStatus): \(String(decoding: errData, as: UTF8.self))")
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
                    "[SessionStatusFlowTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }
    }

    /// Arrival assertions poll (project convention: poll for arrival, fixed window for absence).
    /// An arrival assertion returns as soon as the poll succeeds, so a looser upper bound only costs extra waiting on real failures; 3 seconds is not enough under full parallel load (measured).
    private func waitUntil(_ bound: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: bound)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test("A pane in a background session writes @imux_exit 1:<now> -> after the periodic refresh a failed mark appears; it clears after switching to it")
    func failureAppearsAndClears() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "a"])
        try harness.cli(["new-session", "-d", "-s", "b"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        // If any step throws (#require / select), the session's task must still stop, rather than hang on until the server is killed.
        defer { session.invalidate() }
        session.bind(sink: RecordingSink())
        try await session.start()
        let a = try #require(session.model.sessions.first { $0.name == "a" }?.sessionID)
        let b = try #require(session.model.sessions.first { $0.name == "b" }?.sessionID)
        session.reveal(sessionID: a)
        try await session.select(sessionID: a)

        // Let the startup structural events (automatic-rename after the shell comes up, etc.) land first:
        // `set-option -p` itself produces no control-mode event (measured on tmux 3.6a), so the only reason the mark becomes visible afterwards
        // is the periodic refresh. (This test fails when the interval is changed to 3000 seconds; verified.)
        try await Task.sleep(for: .seconds(1.5))
        let exitValue = "1:\(Int(Date().timeIntervalSince1970))"
        // Write the viewed `a` first, then `b`: when b's mark appears, a's exit code has certainly been written,
        // so "a is not marked" cannot become a vacuous assertion just because it was not yet observed.
        // (A failed exit code is written into a to show it is blocked by the criterion, not that there was nothing to mark.)
        let viewedPane = try harness.cli(["list-panes", "-t", a, "-F", "#{pane_id}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try harness.cli(["set-option", "-p", "-t", viewedPane, "@imux_exit", exitValue])
        let pane = try harness.cli(["list-panes", "-t", b, "-F", "#{pane_id}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try harness.cli(["set-option", "-p", "-t", pane, "@imux_exit", exitValue])

        // The periodic refresh runs every 3 seconds; widening the upper bound to 15 seconds only costs extra waiting on real failures.
        let appeared = await waitUntil(.seconds(15)) {
            if case .failed(let code, _)? = session.health.status(for: b) { return code == 1 }
            return false
        }
        #expect(appeared, "a failed mark should appear within the 3-second periodic refresh")
        #expect(session.health.status(for: a) == nil, "the session being viewed is not marked")

        session.reveal(sessionID: b)
        try await session.select(sessionID: b)
        #expect(await waitUntil { session.health.status(for: b) == nil },
                "the mark must clear after switching to it and viewing it")
        await session.shutdown()
    }
}
