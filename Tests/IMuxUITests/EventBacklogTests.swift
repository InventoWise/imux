import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// Command replies must not crowd out event consumption on the MainActor. Real tmux, isolated socket `imux-ui-<uuid>`.
///
/// The two reds of PaneZoomTests in a full `swift test` had this shape (evidence gathered 2026-10-15): **every line** of the control stream
/// (`%begin`/`%end`/reply data lines) is broadcast by the dispatcher to two MainActor subscribers,
/// one hop each; when the MainActor is crowded by parallel suites it averages about 0.35 seconds each, and `%layout-change`
/// queued behind about 45 reply lines did not get its turn in 10 seconds. Here a "hog" that occupies the MainActor
/// reproduces the same crowding, and two 2000-line captures build up the backlog, without depending on the load of a full run.
@Suite("event backlog", .serialized, .tmux(.session))
@MainActor
struct EventBacklogTests {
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
                    "[EventBacklogTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }
    }

    private func waitUntil(_ bound: Duration, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: bound)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test("when the MainActor is crowded, thousands of lines of command replies do not push %layout-change back by tens of seconds")
    func responseLinesDoNotDelayLayoutEvents() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        // The left pane first spews 3000 lines then stops, filling 2000 lines of history (tmux's default history-limit).
        try harness.cli(["new-session", "-d", "-s", "z", "-x", "100", "-y", "30",
                         "seq 1 3000; exec sleep 600"])
        try harness.cli(["split-window", "-h", "-t", "z"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        try await session.select(sessionID: sid)
        let group = session.paneGroup
        #expect(await waitUntil(.seconds(10)) { group.paneIDs.count == 2 })

        // The hog: occupies the MainActor for 10ms per slice, then yields. Other MainActor tasks wait at least one slice per hop —
        // the same shape as a MainActor crowded by dozens of suites in a full run.
        let stop = HogSwitch()
        let hog = Task { @MainActor in
            while !stop.stopped {
                hogSlice()
                await Task.yield()
            }
        }
        defer { stop.stopped = true; hog.cancel() }

        // Two captures ≈ 4000 reply lines. Before the fix each line took one hop in each of the two subscribers (>= 10ms),
        // backlog of 40+ seconds; after the fix reply lines never enter the MainActor at all.
        for _ in 0..<2 {
            _ = await session.runDirect("capture-pane -p -S -2000 -t %0")
        }
        session.toggleZoom()
        #expect(await waitUntil(.seconds(8)) { group.zoomedPaneID != nil },
                "%layout-change was queued behind the command replies")

        stop.stopped = true
        session.invalidate()
        await session.shutdown()
    }

    /// Occupy the current thread synchronously for 10ms (calling `Thread.sleep` directly is not allowed in an async context).
    private nonisolated func hogSlice() { usleep(10_000) }

    @MainActor
    private final class HogSwitch {
        var stopped = false
    }
}
