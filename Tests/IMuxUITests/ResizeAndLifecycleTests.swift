import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// How resize and external changes behave on a real tmux.
@Suite("Resize and lifecycle", .serialized, .tmux(.session))
@MainActor
struct ResizeAndLifecycleTests {
    /// Records the sink's `resize`. `RecordingSink` swallows resize, so for "does the local terminal
    /// grid keep up with tmux" this file used to have no observation point.
    final class SizingSink: TerminalSink {
        var grids: [(cols: Int, rows: Int)] = []
        func feed(_ bytes: [UInt8]) {}
        func resize(cols: Int, rows: Int) { grids.append((cols, rows)) }
        var last: (cols: Int, rows: Int)? { grids.last }
    }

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

        /// Throws on non-zero exit and includes stderr; see the comment on `EpisodeTests.Harness.cli` for the reason
        /// (a harness that swallows the exit code lets tests silently proceed on a broken premise).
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
            // Read stdout to the end before waitUntilExit, otherwise large output fills the pipe and deadlocks.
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
                .trimmingCharacters(in: .whitespacesAndNewlines)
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
                    "[ResizeAndLifecycleTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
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

    /// After widening, **the local terminal grid eventually catches up with tmux's pane rectangle**.
    ///
    /// The unit-level `PaneGroupTests.resizedPanesGetServerGridApplied` only proves the `apply()` segment:
    /// give it a larger rectangle and it calls `sink.resize`. The whole chain from "we report a
    /// new size" to "tmux really relays out" to "the new rectangle returns to `apply`" had no test walking it.
    /// The symptom when it breaks: the pane view spreads over the new cell count (black background fills),
    /// while SwiftTerm's underlying `Terminal` stays at the old cell count and the text occupies only the left part.
    ///
    /// WARNING, **strength limit; do not treat it as a guard for the fast path**: measured, deleting the whole
    /// `paneGroup.apply(...)` line in `applyLayout` leaves this test green: the new rectangle still arrives through the reconciliation path
    /// (`refreshSnapshot` -> `syncGroup`). So what it guards is "eventual consistency",
    /// not "the `%layout-change` fast path is still alive". The latter is load-bearing for the **feel of dragging**
    /// (the manual acceptance verdict in Phase 3 was "choppy"), and for now only manual acceptance guards it.
    @Test("After widening, the local terminal grid eventually catches up with tmux's pane rectangle")
    func layoutChangeReachesLocalTerminalGrid() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "80", "-y", "24"])

        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }

        let sink = SizingSink()
        try #require(session.paneGroup.controller(for: "%0") != nil,
                     "precondition failed: %0 is not in the group")
        session.paneGroup.controller(for: "%0")?.bind(sink: sink)
        sink.grids.removeAll()   // drop the ones from the rebuild, only look at what resize triggers

        // Simulate dragging the window: container grows -> report new cell count -> tmux relays out -> %layout-change comes back
        session.paneGroup.noteCellSize(CGSize(width: 10, height: 20))
        session.paneGroup.noteContainerSize(CGSize(width: 1320, height: 760))

        var served = ""
        for _ in 0..<50 where served != "132x38" {
            try await Task.sleep(for: .milliseconds(100))
            served = try harness.cli(["list-panes", "-t", "%0", "-F", "#{pane_width}x#{pane_height}"])
        }
        try #require(served == "132x38", "precondition failed: tmux did not follow to the new size, got \(served)")

        // Once tmux is in place, the local grid must also be in place within bounded time.
        var local: (cols: Int, rows: Int)?
        for _ in 0..<30 where local?.cols != 132 {
            try await Task.sleep(for: .milliseconds(100))
            local = sink.last
        }
        #expect(local?.cols == 132 && local?.rows == 38,
                "the local terminal grid did not catch up with tmux's 132x38, got \(String(describing: local))")
    }

    /// The real cold-start order: **this is a regression found in manual acceptance**: after launch the terminal does not fill the window,
    /// and it only lines up after dragging the window. Measured evidence: iMux's control client stayed at 80 columns (the initial value at connect)
    /// for 12 seconds after launch and did not send a single `refresh-client -C`.
    ///
    /// The order is decided by the GUI and none of the three steps can be moved:
    /// 1. `GeometryReader`'s `.onChange(initial: true)` reports the container **pixels** before the episode:
    ///    at that moment no SwiftTerm view has been built yet, the cell size is unknown,
    ///    the cell count cannot be computed, so it can only be stored for now.
    /// 2. Select a session -> `beginEpisode` swaps in a new group.
    /// 3. The view arrives, and only now does the cell size arrive for the first time.
    ///
    /// All the other resize tests in this file report the size only **after** `select`, which sidesteps
    /// step 1: those tests were written to the shape of the bug, so they never hit it.
    @Test("Cold-start order: the container size comes before the cell size and the episode, and must still be reported to tmux")
    func containerSizeBeforeCellSizeAndEpisodeStillReachesTmux() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "80", "-y", "24"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()

        // 1. Container pixels arrive first, cell size unknown -> the cell count cannot be computed at this moment
        session.paneGroup.noteContainerSize(CGSize(width: 1320, height: 760))

        // 2. The episode swaps the group
        let first = try #require(session.model.sessions.first)
        try await session.select(sessionID: first.sessionID)
        session.bind(sink: RecordingSink())

        // 3. The cell size finally arrives -> 1320/10=132, 760/20=38 should be computed and reported at this moment
        session.paneGroup.noteCellSize(CGSize(width: 10, height: 20))

        var size = ""
        for _ in 0..<50 where size != "132x38" {
            try await Task.sleep(for: .milliseconds(100))
            size = try harness.cli(["list-panes", "-t", "%0", "-F", "#{pane_width}x#{pane_height}"])
        }
        #expect(size == "132x38", "after the cell size arrives the container size should be recomputed and reported, got \(size)")
        await session.shutdown()
    }

    /// §58 (v0.3, revised by measurement): **report the size on shared sessions as usual**,
    /// and leave arbitration to tmux's `window-size`: the default `latest` means "the most recently used client
    /// wins", and every normal client reports its own size.
    ///
    /// This test used to assert the opposite ("not a single pixel moves"). The reversal is based on the actual consequence exposed in manual
    /// acceptance: the user has a terminal open elsewhere on nearly every session
    /// (measured: 6 of 7), and the old rule left iMux never fitting; the product's core promise
    /// (discover the sessions you already have) fought with its own rule.
    ///
    /// The shared marker itself must still be recognized: the status bar uses it to explain "why it does not fill".
    ///
    /// This also guards the root-cause regression of "layout before adopt" (found in Phase 1 acceptance, formerly a separate
    /// `layoutBeforeAdoptStillReachesTmux` with exactly the same steps as this one, now merged in): when view layout
    /// came before adopt that size was dropped, tmux stayed forever at TerminalOptions' default 80x24,
    /// and the terminal did not fill the window. Since Phase 2 every episode gets a new controller, so reproduce in the GUI's real
    /// order: start the episode (view not built yet, sink not in place) -> layout reports the size ->
    /// makeNSView binds the sink -> rebuild completes. The size that arrived before binding must still count.
    /// Deliberately **not** binding before start: that would make select finish the rebuild synchronously, leaving no place for layout in between.
    @Test("On a shared session the size is still reported to tmux")
    func resizesEvenWhenSessionIsShared() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "shared", "-x", "120", "-y", "40"])

        // Create "someone else": another control client attached to the same session.
        let other = TmuxControlClient(config: .init(
            tmuxPath: harness.tmux, socketName: harness.socket,
            sessionName: "shared", rows: 40, cols: 120))
        try await other.connect()
        defer { Task { await other.disconnect() } }
        try await Task.sleep(for: .milliseconds(300))

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let first = try #require(session.model.sessions.first)
        try await session.select(sessionID: first.sessionID)   // episode is up, sink not in place

        // GUI order (see the comment above): layout arrives first, the view then binds the sink and triggers the rebuild.
        // This way "the view really wants 60x20" is an intent that actually exists, rather than never having been mentioned.
        session.paneGroup.reportClientGrid(cols: 60, rows: 20)
        session.bind(sink: RecordingSink())

        // First wait for the rebuild to land (arrival assertion, polling).
        for _ in 0..<50 where session.paneController.paneID == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        // After polling a #require is mandatory: without it, even if the episode never completed the test would go on,
        // and "never reached the step of sending the size" of course changes no size, so the test would be always green.
        try #require(session.paneController.paneID != nil,
                     "the episode did not finish rebuilding within 5 seconds: \"does it fight over the size\" has not even been tested yet")
        var size = ""
        for _ in 0..<50 where size != "60x20" {
            try await Task.sleep(for: .milliseconds(100))
            size = try harness.cli(["list-panes", "-t", "%0", "-F", "#{pane_width}x#{pane_height}"])
        }
        // An exact assertion, not `!= "120x40"`: the latter passes for any wrong size (even 0 or an empty string
        // would pass), while what we need to prove is "the server really adopted the 60x20 we reported": compare both width and height,
        // comparing width only would miss "the row count was lost before binding".
        #expect(size == "60x20", "on a shared session the size did not follow us, got \(size)")
        #expect(session.paneGroup.isSharedWithOtherClients,
                "this session should be recognized as still connected by someone else")
        await session.shutdown()
    }

    // MARK: - External structural changes

    /// tmux can always be modified externally (design doc §22, §49 item 5): when another client changes the structure,
    /// without the user doing anything in iMux it must be reconciled into the model via StateReconciler.
    /// Formerly three tests each starting its own tmux (external window rename, session rename, new session),
    /// differing only by one CLI command and one criterion, now merged into one parameterized test.
    enum ExternalChange: CaseIterable, CustomTestStringConvertible {
        case renameWindow, renameSession, newSession

        var testDescription: String {
            switch self {
            case .renameWindow: "external rename-window is reflected in tabs"
            case .renameSession: "external rename-session is reflected in the session list"
            case .newSession: "an externally created session appears in the list"
            }
        }

        var command: [String] {
            switch self {
            case .renameWindow: ["rename-window", "-t", "t:0", "external-name"]
            case .renameSession: ["rename-session", "-t", "t", "after"]
            case .newSession: ["new-session", "-d", "-s", "second", "-x", "80", "-y", "24"]
            }
        }

        @MainActor
        func reached(_ model: AppModel, viewing sid: String) -> Bool {
            switch self {
            case .renameWindow: model.tabs(in: sid).contains { $0.name == "external-name" }
            case .renameSession: model.sessions.contains { $0.name == "after" }
            case .newSession: model.sessions.contains { $0.name == "second" }
            }
        }
    }

    @Test("External structural changes are reconciled into the model", arguments: ExternalChange.allCases)
    func externalStructureChangeReachesTheModel(_ change: ExternalChange) async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "80", "-y", "24"])

        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }
        let sid = try #require(session.model.selectedSessionID)
        try #require(session.model.sessions.count == 1)
        // Precondition: the criterion does not hold before the change, otherwise the polling below is always green.
        try #require(!change.reached(session.model, viewing: sid))

        try harness.cli(change.command)

        var reached = false
        for _ in 0..<60 where !reached {
            try await Task.sleep(for: .milliseconds(100))
            reached = change.reached(session.model, viewing: sid)
        }
        #expect(reached, "the external change was not reflected in the model within 6 seconds: \(change.command)")
    }
}
