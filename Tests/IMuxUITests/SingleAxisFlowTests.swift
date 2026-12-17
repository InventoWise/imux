import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// Single navigation axis (spec 2026-10-15 §1): main area = the current window of the selected session; iMux does not change tmux structure.
@Suite("Single navigation axis", .serialized, .tmux(.session))
@MainActor
struct SingleAxisFlowTests {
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
                    "[SingleAxisFlowTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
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

    private func structure(_ harness: Harness) throws -> String {
        try harness.cli(["list-windows", "-a", "-F", "#{session_name} #{window_id} #{window_panes}"])
    }

    @Test("Click a sidebar session: only its current window is on screen, tmux structure is unchanged, and there is only one control client")
    func revealShowsOnlyCurrentWindow() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "a"])
        try harness.cli(["new-session", "-d", "-s", "b"])
        try harness.cli(["new-window", "-t", "b"])            // b has two windows
        let before = try structure(harness)

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let b = try #require(session.model.sessions.first { $0.name == "b" }?.sessionID)
        session.reveal(sessionID: b)
        try await session.select(sessionID: b)

        #expect(session.model.selectedSessionID == b)
        #expect(session.model.selectedWindowID != nil)
        #expect(try structure(harness) == before, "navigation must not change tmux's session / window structure")
        let clients = try harness.cli(["list-clients", "-F", "#{client_name}"])
            .split(separator: "\n").count
        #expect(clients == 1, "there should be only one control client (the auxiliary connection was removed)")
        session.invalidate()
        await session.shutdown()
    }

    @Test("The session being viewed is killed externally: land on a window of another live session")
    func viewedSessionKilledExternally() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "a"])
        try harness.cli(["new-session", "-d", "-s", "b"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let a = try #require(session.model.sessions.first { $0.name == "a" }?.sessionID)
        let b = try #require(session.model.sessions.first { $0.name == "b" }?.sessionID)
        session.reveal(sessionID: b)
        try await session.select(sessionID: b)

        try harness.cli(["kill-session", "-t", "b"])
        #expect(await waitUntil {
            session.model.selectedSessionID == a && session.model.selectedWindowID != nil
        })
        #expect(await waitUntil {
            session.model.selectedWindowID.map { session.paneGroups[$0] != nil } ?? false
        }, "the new window must start an episode, the screen cannot be empty")
        session.invalidate()
        await session.shutdown()
    }

    /// Killing the viewed window externally: the child row disappears, the selection falls back to the surviving window, and the new episode
    /// really rebuilds the surviving window's picture (the criterion of the former `TabFlowTests.externalKillOfViewedWindowRecovers`,
    /// now merged in): merely seeing an entry in `paneGroups` cannot prove the screen is not black.
    @Test("A session with two windows has one killed externally: the child row disappears and the selection lands on the remaining one")
    func sidebarRowsFollowExternalKill() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "a", "-x", "80", "-y", "24"])
        try harness.cli(["send-keys", "-t", "a:0", "echo SURVIVOR", "Enter"])
        try harness.cli(["new-window", "-t", "a"])
        try await Task.sleep(for: .milliseconds(500))
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        let sink = RecordingSink()
        session.bind(sink: sink)
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        let rows = session.model.sidebarWindows(of: sid)
        try #require(rows.count == 2)
        await session.show(windowID: rows[1].windowID)
        #expect(session.model.selectedWindowID == rows[1].windowID)

        // Look only at the bytes fed in after the kill: whether SURVIVOR appeared in the earlier picture is irrelevant to the fallback.
        let mark = sink.fed.count
        try harness.cli(["kill-window", "-t", rows[1].windowID])
        #expect(await waitUntil {
            session.model.sidebarWindows(of: sid).isEmpty
                && session.model.selectedWindowID == rows[0].windowID
                && session.paneGroups[rows[0].windowID] != nil
        })
        #expect(await waitUntil {
            String(decoding: sink.fed[mark...], as: UTF8.self).contains("SURVIVOR")
        }, "did not fall back to the surviving window and rebuild its picture")
        session.invalidate()
        await session.shutdown()
    }

    @Test("Clicking a child row across sessions: land on the clicked window, not that session's active window")
    func showCrossSessionLandsOnClickedWindow() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "a"])
        try harness.cli(["new-session", "-d", "-s", "b"])
        try harness.cli(["new-window", "-t", "b"])  // the new window becomes b's active one
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let a = try #require(session.model.sessions.first { $0.name == "a" }?.sessionID)
        let b = try #require(session.model.sessions.first { $0.name == "b" }?.sessionID)
        session.reveal(sessionID: a)
        let target = try #require(
            session.model.tabs(in: b).first { !$0.isActive }?.windowID)
        await session.show(windowID: target)
        #expect(await waitUntil {
            session.model.selectedSessionID == b
                && session.model.selectedWindowID == target
                && session.paneGroups[target] != nil
        })
        session.invalidate()
        await session.shutdown()
    }

    @Test("Reopening stays on the last viewed session (tmux's session_last_attached)")
    func reopensOnLastAttachedSession() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        for name in ["a", "b", "c"] { try harness.cli(["new-session", "-d", "-s", name]) }

        let first = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        first.bind(sink: RecordingSink())
        try await first.start()
        // session_last_attached is a second-resolution timestamp: landing in the same second as the bootstrap attach produces a tie.
        try await Task.sleep(for: .milliseconds(1100))
        let c = try #require(first.model.sessions.first { $0.name == "c" }?.sessionID)
        first.reveal(sessionID: c)
        try await first.select(sessionID: c)
        first.invalidate()
        await first.shutdown()

        let second = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        second.bind(sink: RecordingSink())
        try await second.start()
        #expect(second.model.selectedSessionID == c)
        #expect(second.attachedSessionID == c)
        second.invalidate()
        await second.shutdown()
    }
}
