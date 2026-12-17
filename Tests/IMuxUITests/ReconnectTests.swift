import Foundation
import TmuxTestSupport
import SwiftTerm
import SwiftUI
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// The **way out** after a disconnect.
///
/// The previous round only got as far as "telling the truth" (`%exit` writes state `.failed` instead of pretending to be connected), but the status bar
/// line of small print is not a way out: the user closes tabs one by one down to the last, confirms, the session disappears,
/// the tmux server exits by itself, and the UI is left completely dead: blank terminal, empty tab strip, nothing clickable.
/// This suite covers three things: state is cleaned up on disconnect, reconnecting works once the server is back, and with no session
/// the user gets guidance instead of an error.
@Suite("Disconnect and reconnect", .serialized, .tmux(.session))
@MainActor
struct ReconnectTests {
    final class RecordingSink: TerminalSink {
        var fed: [UInt8] = []
        func feed(_ bytes: [UInt8]) { fed.append(contentsOf: bytes) }
        func resize(cols: Int, rows: Int) {}
        var text: String { String(decoding: fed, as: UTF8.self) }
    }

    /// Isolated socket: never touch the user's default server (real working sessions run there).
    /// Deliberately duplicated from the same-named type in EpisodeTests / TabFlowTests: a self-contained test suite
    /// takes priority over DRY (existing project convention).
    private struct Harness {
        let socket: String
        let tmux: String

        init() throws {
            socket = "imux-ui-\(UUID().uuidString.prefix(8))"
            tmux = try TmuxDiscovery.find().path
        }

        /// Throws on non-zero exit and includes stderr; see the comment on `EpisodeTests.Harness.cli` for the reason
        /// (a harness that swallows the exit code lets tests silently proceed on a broken premise).
        /// This suite has calls that **deliberately** fail (listing after the server is already dead);
        /// those callers use `try?` themselves.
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
                    "[ReconnectTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }
    }

    // MARK: - Polling helpers (arrival assertions always poll; this project got bitten by fixed sleeps 4 times, causing flakiness)

    /// Polls until "the connection is recognized as disconnected". Returns false = not seen within 5 seconds.
    private func waitForDisconnect(_ session: IMuxSession) async throws -> Bool {
        for _ in 0..<50 {
            if case .failed = session.model.status { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        if case .failed = session.model.status { return true }
        return false
    }

    /// Polls until some text appears in the sink. Returns false = not seen within 5 seconds.
    private func waitForText(_ sink: RecordingSink, _ needle: String) async throws -> Bool {
        for _ in 0..<50 {
            if sink.text.contains(needle) { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return sink.text.contains(needle)
    }

    /// Completes one `select(windowID:)` within the deadline. Returns false = did not return in time.
    ///
    /// **Must not** be a bare `try await session.select(...)`: if the barrier hangs it never returns,
    /// the whole test hangs, and the failure message does not show which step it stuck at. This wrapper turns "hang" into
    /// a speaking assertion; it is exactly the user-side criterion for the load-bearing Minor
    /// "after reconnect, drain waits forever".
    private func selectWithinDeadline(
        _ session: IMuxSession, _ windowID: String
    ) async throws -> Bool {
        final class Flag { var done = false }
        let flag = Flag()
        let task = Task { @MainActor in
            try? await session.select(windowID: windowID)
            flag.done = true
        }
        for _ in 0..<100 where !flag.done {
            try await Task.sleep(for: .milliseconds(50))
        }
        if !flag.done { task.cancel() }
        return flag.done
    }

    // MARK: - 1. Clean up state on disconnect

    /// After the server dies, the model must not keep a whole set of sessions/windows that no longer exist.
    ///
    /// Measured before the fix (probe): after `%exit`, `sessions=1, selected=$0, snapshot=present`
    /// all stayed as they were; the UI showed a row of unclickable tabs and a session that was gone.
    /// Worse, reconnecting would stack on top of that wreckage: `visibleEpisodePaneID` still remembers `%0`,
    /// and the new server's first pane is also called `%0`, so the idempotency guard treats the first select after reconnect as
    /// "already viewing" and returns directly; the episode is never created.
    @Test("Server dies: status becomes disconnected, and model plus episode coordinates are cleared together")
    func serverDeathClearsTheStaleModel() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "solo", "-x", "80", "-y", "24"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        let tabs = session.model.tabs(in: sid)
        try #require(tabs.count == 1)
        try await session.select(windowID: tabs[0].windowID)
        try #require(session.paneController.paneID != nil, "precondition failed: the episode did not start")
        let retired = session.paneController
        // Pin the high-water mark **before** disconnecting. Without it, the "reset to 0" below would be vacuously true:
        // a pipeline that never ran a command also reads 0/0, so "reset" cannot be told apart from "never used".
        // One select runs at least one `refresh-client -A '%0:on'` (see completeEpisode),
        // so this is necessarily > 0; reading 0 means select did not finish and every later assertion loses its premise.
        let highWater = session.enqueuedSeq
        try #require(highWater > 0,
                     "precondition failed: no command went through the pipeline before the disconnect, so 'sequence numbers reset with the connection' cannot be checked")

        try harness.cli(["kill-server"])

        try #require(await waitForDisconnect(session),
                     "after 5 seconds the status is still \(session.model.status): the connection is dead but nobody said anything")

        #expect(session.model.sessions.isEmpty, "after disconnect the model still holds \(session.model.sessions.count) sessions")
        #expect(session.model.selectedSessionID == nil)
        #expect(session.model.selectedWindowID == nil)
        #expect(session.model.snapshot == nil)
        #expect(session.paneController.paneID == nil, "after disconnect the episode still adopts a pane that no longer exists")
        // The retired controller must be replaced entirely, not just detached: it carries an `onSinkBound`
        // capturing the old pane; on reconnect the view rebinds the sink and triggers it, and both completeEpisode guards
        // hold at that moment (not yet replaced + just detached), so the old coordinates would be streamed, adopted and captured
        // into the new connection. The only criterion is instance identity: the closure itself is invisible.
        #expect(session.paneController !== retired,
                "after disconnect the paneController is still the retired one: its onSinkBound still captures the previous connection's pane")
        // The command channel is torn down entirely, not "cleared and reused": `teardownConnection` drops the pipeline
        // instance, and sequence numbers die with it (read as 0). All the strength of the criterion lies in the `highWater > 0`
        // precondition above: it turns this from "0 == 0" into "the books that reached \(highWater) are really gone".
        // Form that would turn red: teardown reuses the same pipeline but forgets to reset the sequence numbers, and after reconnect
        // the barrier of drainCommands() waits for a target that can never be reached (switching tabs hangs forever).
        #expect(session.enqueuedSeq == 0 && session.completedSeq == 0,
                "after disconnect the command sequence is still at \(session.enqueuedSeq)/\(session.completedSeq) (high-water before disconnect \(highWater)): the previous connection's in-flight accounting was inherited by the new connection")
        await session.shutdown()
    }

    /// The control client process itself is SIGKILLed: the pty drops directly, **no `%exit`**.
    ///
    /// This is a different way to die than `kill-server`, with the difference verified: `kill-server`
    /// hits the server, our own `tmux -CC` client process is still alive and will dutifully
    /// send an `%exit` before quitting, so that path has a message. When the client process itself is killed
    /// (crash, reaped by OOM) nobody says anything and the event stream just ends quietly.
    /// Without handling this case the app would stay at "● tmux connected",
    /// the recovery entry would never appear, and that is exactly when it is needed most.
    @Test("A control client process killed by SIGKILL (no %exit) must also be recognized as a disconnect")
    func abruptClientDeathIsStillDetected() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "solo", "-x", "80", "-y", "24"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        guard case .connected = session.model.status else {
            Issue.record("precondition failed: after start the status is not connected, got \(session.model.status)")
            return
        }

        let pid = try #require(controlClientPID(harness),
                               "could not find our own control client process, the test criterion does not hold")
        kill(pid, SIGKILL)

        let detected = try await waitForDisconnect(session)
        #expect(detected, "after the control client was killed, the status was still \(session.model.status) 5 seconds later")
        #expect(session.model.sessions.isEmpty)
        await session.shutdown()
    }

    /// Finds the control client process we spawned ourselves (`tmux -L <socket> -CC …`).
    /// The socket name contains a UUID, so this pattern cannot hit anyone else's tmux, including the real sessions
    /// running on the user's default server.
    private func controlClientPIDs(_ harness: Harness) -> [pid_t] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        // The pattern must not start with `-` (pgrep would swallow it as an option; measured: returns empty),
        // so start from the socket name, which carries a UUID and is unique enough.
        process.arguments = ["-f", "\(harness.socket) -CC"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n").compactMap { pid_t($0) }
    }

    private func controlClientPID(_ harness: Harness) -> pid_t? {
        controlClientPIDs(harness).first
    }

    /// The pid of the tmux **server** itself (not our `-CC` client process).
    /// `display-message -p '#{pid}'` asks the server.
    private func tmuxServerPID(_ harness: Harness) -> pid_t? {
        guard let out = try? harness.cli(["display-message", "-p", "#{pid}"]) else { return nil }
        return pid_t(out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The third way to die: **the connection stays up but the other side is silent**.
    ///
    /// The first two (`%exit` from `kill-server`, stream end from a SIGKILLed client) both make the PTY
    /// read something, each with its own detection. This one has nobody saying anything: the socket is still connected, the fd is still there,
    /// the event stream does not end, and commands sent out never get a follow-up. The real-world equivalent is a server swapped to death,
    /// stopped by a debugger, or a machine that hung entirely: the user sees a UI frozen on the last frame,
    /// with **no way out** (status is still "connected", the recovery entry does not appear).
    /// `CommandPipeline.commandTimeout` exists for this case.
    ///
    /// Until now there were only pipeline-side unit tests (injecting a 100ms `CommandPipeline`). The wiring hooked up from
    /// `IMuxSession.connect()` (timeout callback -> epoch guard ->
    /// `noteControlClientExit` -> clear model -> `.failed` -> the reconnect entry in the terminal area)
    /// had **zero coverage as a whole**, and it is the thing this debt is really meant to buy.
    ///
    /// SIGSTOP is the only way to reliably construct "does not answer": killing a process always produces EOF,
    /// which takes the other two paths and never reaches the timeout decision.
    @Test("Server frozen (connected but not answering): a command timeout also surfaces the reconnect entry")
    func frozenServerIsDetectedByCommandTimeout() async throws {
        let harness = try Harness()
        try harness.cli(["new-session", "-d", "-s", "solo", "-x", "80", "-y", "24"])
        let serverPID = try #require(tmuxServerPID(harness),
                                     "could not get the server pid, so this test's premise does not hold")

        // WARNING, cleanup order is load-bearing: **SIGCONT first, then kill**, and it must be in the same defer
        // (splitting into two defers would rely on the implicit "registered last runs first" rule). A stopped process still receives
        // signals but does not handle them; the `kill-server` CLI inside `harness.kill()` would connect to a socket that does not
        // answer and block forever in `waitUntilExit`: the test process hangs on the spot,
        // leaving behind a tmux server that neither responds nor exits, and an orphan socket file.
        defer {
            kill(serverPID, SIGCONT)
            harness.kill()
        }

        // Production default is 10s (`CommandPipeline.defaultCommandTimeout`). Injecting 500ms
        // brings this E2E under a second; the death verdict takes the **same** path, only this one number
        // differs; for the reason see `IMuxSession.commandTimeout`.
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux,
                                 commandTimeout: .milliseconds(500))
        session.bind(sink: RecordingSink())
        try await session.start()
        guard case .connected = session.model.status else {
            Issue.record("precondition failed: after start the status is not connected, got \(session.model.status)")
            return
        }

        kill(serverPID, SIGSTOP)
        // A most ordinary fire-and-forget command: every keystroke in the GUI has this shape,
        // and keystrokes are exactly where the user first notices "no response".
        session.enqueue("display-message -p frozen")

        #expect(try await waitForDisconnect(session),
                "after the server froze, the status was still \(session.model.status) 5 seconds later: the UI is frozen on the last frame, the user has no way out")
        // The criterion is more than "state changed": the small status-bar line is not a way out, the reconnect entry in the terminal area is (§33).
        #expect(RecoveryPrompt(status: session.model.status) != nil,
                "disconnected but no recovery entry is offered: this is where this whole chain is supposed to end")
        // The model must be cleaned up too, otherwise the UI keeps a row of unclickable tabs.
        #expect(session.model.sessions.isEmpty,
                "after the timeout disconnect the model still holds \(session.model.sessions.count) sessions")
        await session.shutdown()
    }

    /// Clicking "Reconnect" twice must not create two connections.
    ///
    /// One click on the panel button spawns a `Task`; two clicks less than an event-loop turn apart still
    /// spawn one each; without mutual exclusion the two connects each start a PTY + a `tmux -CC`
    /// subprocess, and the later one overwrites `self.client`: the earlier one is referenced by no one and cleaned up by no one,
    /// becoming an orphan client that never exits (tmux sees it as attached forever,
    /// which keeps affecting the `session_attached` count and thus the letterbox decision).
    /// The criterion is the **process count**: the socket name carries a UUID, so what `pgrep` counts can only be ours.
    @Test("Clicking \"Reconnect\" twice establishes only one connection")
    func concurrentReconnectsCollapseIntoOne() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "solo", "-x", "80", "-y", "24"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        let sink = RecordingSink()
        session.bind(sink: sink)
        try await session.start()
        try #require(controlClientPIDs(harness).count == 1,
                     "precondition failed: a single normal connection already has more than one control client process")

        async let first: Void = session.reconnect()
        async let second: Void = session.reconnect()
        _ = await (first, second)

        guard case .connected = session.model.status else {
            Issue.record("after concurrent reconnect the status is not connected, got \(session.model.status)")
            return
        }
        #expect(controlClientPIDs(harness).count == 1,
                "concurrent reconnect left \(controlClientPIDs(harness).count) control client processes")

        // And the remaining one is **alive**: it can start an episode and receive live output.
        let sid = try #require(session.model.selectedSessionID)
        let tabs = session.model.tabs(in: sid)
        try #require(tabs.count == 1)
        #expect(try await selectWithinDeadline(session, tabs[0].windowID))
        let pane = try #require(session.model.activePane(inWindow: tabs[0].windowID))
        let live = RecordingSink()
        session.paneController.bind(sink: live)
        try harness.cli(["send-keys", "-t", pane.paneID, "echo AFTER_RACE", "Enter"])
        #expect(try await waitForText(live, "AFTER_RACE"), "the connection left after concurrent reconnect is dead")
        await session.shutdown()
    }

    // MARK: - 2. Reconnect after the server is back

    /// The complete way out: server dies -> the user recreates the session in a terminal -> clicks "Reconnect" ->
    /// everything works as usual (switching tabs, receiving live output).
    ///
    /// Each of the three criteria watches one specific reset item:
    /// - **Live output** (send-keys issued **after** the episode is established) can only arrive via the event stream.
    ///   The dispatcher is single-use: reusing the old instance gives subscribers an empty stream that ends immediately;
    ///   the connection looks fine and commands can be sent, but not a single `%output` arrives.
    ///   The capture rebuild goes through `client.run` directly and cannot mask this, so the bytes must
    ///   only be produced **after** the episode is established.
    /// - **Switching tabs returns within the deadline** watches the `enqueuedSeq/completedSeq` reset:
    ///   without the reset the barrier waits for a sequence number that never arrives.
    /// - **The first select really started an episode** watches the `visibleEpisodePaneID` reset:
    ///   the new server's panes are still numbered from `%0`, so leftover coordinates would "match" by coincidence.
    /// The **mirror image** of the cold-start regression: reconnect also goes through `teardown()` + a new group,
    /// and the size facts are likewise dropped on the group swap. And `GeometryReader`'s
    /// `.onChange(initial: true)` fires only once in its lifetime and reconnect gives it no second chance,
    /// so if they are not carried over, after reconnect the terminal stays at the new server's size forever,
    /// until the user drags the window by hand. The window size is a property of **this window of ours**,
    /// not a coordinate of the previous connection; it still holds across connections and must be carried over.
    @Test("After reconnect no window movement is needed; the size catches up on its own")
    func reconnectKeepsWindowSizeWithoutAnotherLayoutPass() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "before", "-x", "80", "-y", "24"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let firstSid = try #require(session.model.selectedSessionID)
        try await session.select(sessionID: firstSid)

        // Before the disconnect: layout is done and both size facts are present (1320/10=132, 760/20=38).
        session.paneGroup.noteCellSize(CGSize(width: 10, height: 20))
        session.paneGroup.noteContainerSize(CGSize(width: 1320, height: 760))
        var before = ""
        for _ in 0..<50 where before != "132x38" {
            try await Task.sleep(for: .milliseconds(100))
            // This Harness's cli does **not trim** (unlike the one in ResizeAndLifecycleTests),
            // so without stripping the newline the comparison never holds and the loop spins 50 times.
            before = try harness.cli(["list-panes", "-t", "%0", "-F", "#{pane_width}x#{pane_height}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try #require(before == "132x38", "precondition failed: no size was reported even before the disconnect, got \(before)")

        try harness.cli(["kill-server"])
        try #require(await waitForDisconnect(session),
                     "precondition failed: the connection was not recognized as dead")
        try harness.cli(["new-session", "-d", "-s", "after", "-x", "80", "-y", "24"])

        session.bind(sink: RecordingSink())
        await session.reconnect()
        guard case .connected = session.model.status else {
            Issue.record("after reconnect the status is not connected, got \(session.model.status)")
            return
        }

        // After reconnect the caller does the select (in the GUI it is driven by the sidebar/ContentView;
        // `reconnect()` does not start an episode itself). **This step cannot be omitted**: without it
        // the pane group is empty, and "no size reported" only means there is no episode, unrelated to what this test checks.
        let sid = try #require(session.model.selectedSessionID)
        try await session.select(sessionID: sid)

        // From here on **deliberately report no more sizes**: the real GUI will not get a second onChange either.
        var after = ""
        for _ in 0..<50 where after != "132x38" {
            try await Task.sleep(for: .milliseconds(100))
            after = try harness.cli(["list-panes", "-t", "%0", "-F", "#{pane_width}x#{pane_height}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        #expect(after == "132x38", "after reconnect it should restore the window size by itself instead of staying at 80x24, got \(after)")
        await session.shutdown()
    }

    @Test("After the server comes back, reconnect works, and switching tabs and live output are both normal")
    func reconnectAfterServerRestartRestoresLiveOutput() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        // Before death and after revival the **shapes are the same** (two windows, the second active);
        // this is not filler: the new server's ids still start numbering from $0/@0/%0, so "the previous connection's
        // coordinates" would **happen to match** the new connection's: the leftover `visibleEpisodePaneID`
        // is exactly what swallows the first select after reconnect in that situation. The user's real scenario has exactly this
        // shape (recreating the sessions following their old habits).
        try harness.cli(["new-session", "-d", "-s", "before", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-a", "-t", "before:{end}"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let firstSid = try #require(session.model.selectedSessionID)
        let firstTabs = session.model.tabs(in: firstSid)
        try #require(firstTabs.count == 2)
        // Look at the second tab: its pane is `%1`, and after reconnect the active window's pane will also be `%1`.
        try await session.select(windowID: firstTabs[1].windowID)
        try #require(session.paneController.paneID == "%1",
                     "precondition failed: it was not %1 that was being viewed before the disconnect, so the coordinate-collision criterion does not hold")
        // The sequence high-water mark before the disconnect: after reconnect it serves as the reference, see the assertion below.
        let highWater = session.enqueuedSeq
        try #require(highWater > 0, "precondition failed: no command went through the pipeline before the disconnect")

        try harness.cli(["kill-server"])
        try #require(await waitForDisconnect(session),
                     "precondition failed: the connection was not recognized as dead")

        // The user goes back to the terminal and recreates the session (the only way to create a session in Phase 1).
        try harness.cli(["new-session", "-d", "-s", "after", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-a", "-t", "after:{end}"])

        // The new render target: the picture after reconnect must land on it.
        let sink = RecordingSink()
        session.bind(sink: sink)

        await session.reconnect()

        guard case .connected = session.model.status else {
            Issue.record("after reconnect the status is not connected, got \(session.model.status)")
            return
        }
        // The sequence must **fall back below the high-water mark**. This used to be `enqueuedSeq == completedSeq`:
        // that is structurally always true (teardown always sets `pipeline = nil`, both sides read as 0),
        // so it could not detect a missing reset, while the failure text still described a bug class that structure has already eliminated.
        //
        // Compared against the pre-disconnect high-water mark it is at least a **measurement with a reference**: if sequence numbers
        // kept accumulating across connections, this would turn red on the spot.
        //
        // WARNING, an honest statement of its strength limits; do not treat it as load-bearing: the invariant "reset across connections"
        // is currently pinned by three structures together (teardown drops the instance / connect makes a new instance /
        // the `CommandPipeline` `start` precondition forbids reusing the same instance), and any single-point
        // regression would hit the first two first. The failure shape that would really hang people is "sequence numbers unbalanced at disconnect
        // (enqueued > completed) and carried into the new connection": that is guarded by the deadline in the
        // `selectWithinDeadline` below (barrier stuck = switching tabs never returns),
        // which is the user-side criterion. This one is a **cheap sentinel** for the same thing.
        #expect(session.enqueuedSeq < highWater,
                "after reconnect the sequence numbers did not fall back (got \(session.enqueuedSeq)/\(session.completedSeq), high-water before disconnect \(highWater)): the pipeline was not replaced by a new instance, and the barrier would wait for a target from the previous connection")
        let sid = try #require(session.model.selectedSessionID)
        let tabs = session.model.tabs(in: sid)
        try #require(tabs.count == 2, "after reconnect the model should have the new server's two windows, got \(tabs.count)")

        // The second tab (the one whose coordinates collided with before the disconnect): the episode must really start.
        // The leftover `visibleEpisodePaneID` would make the idempotency guard treat this select as
        // "already viewing" and return directly: the user sees a black screen that never refreshes.
        #expect(try await selectWithinDeadline(session, tabs[1].windowID),
                "the first tab switch after reconnect did not return: most likely stuck on the barrier in drainCommands")
        let pane1 = try #require(session.model.activePane(inWindow: tabs[1].windowID))
        try #require(pane1.paneID == "%1", "precondition failed: the new server's coordinates did not collide with the old ones")
        #expect(session.paneController.paneID == pane1.paneID,
                "no episode started after reconnect (visibleEpisodePaneID is still on the previous connection's coordinates)")

        // Live output: the bytes are produced only after the episode is established, so they can only arrive via the event stream.
        try harness.cli(["send-keys", "-t", pane1.paneID, "echo LIVE_W1", "Enter"])
        #expect(try await waitForText(sink, "LIVE_W1"),
                "no live output after reconnect: the event subscription was not renewed with the connection")

        // Switch tab once more: the barrier is not stuck and the rebuild really completed (the direct criterion for that load-bearing Minor).
        #expect(try await selectWithinDeadline(session, tabs[0].windowID),
                "the second tab switch after reconnect did not return: barrier stuck")
        let pane0 = try #require(session.model.activePane(inWindow: tabs[0].windowID))
        #expect(session.paneController.paneID == pane0.paneID, "the second tab switch did not move to a new episode")
        let sink0 = RecordingSink()
        session.paneController.bind(sink: sink0)
        try harness.cli(["send-keys", "-t", pane0.paneID, "echo LIVE_W0", "Enter"])
        #expect(try await waitForText(sink0, "LIVE_W0"), "the new tab switched to receives no live output")

        await session.shutdown()
    }

    // MARK: - 2b. The way out is really placed in the terminal area (view layer)

    /// On disconnect the terminal area **gives way** to the recovery panel; after reconnect the terminal comes back.
    ///
    /// The previous tests all covered the model and protocol layers. This one tests the layer the user actually sees: the status bar
    /// line of small print is too easy to overlook when the whole UI is dead, so the way out must occupy the largest
    /// area. The criterion is whether a `TerminalView` can still be found in the host view tree: when the panel moves up
    /// SwiftUI removes the terminal entirely, and after reconnecting and viewing a window again a
    /// **new instance** appears (§13: switching episode must switch render target).
    ///
    /// Deliberately does not call `session.bind(sink:)`: in the GUI path the sink is created on the spot by `makeNSView`,
    /// and going through `bind` would mix in the headless path (for the reason see the comment on `IMuxSession.bind`).
    @Test("On disconnect the terminal area gives way to the recovery panel; after reconnect the terminal comes back")
    func recoveryPanelTakesOverTheTerminalArea() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "solo", "-x", "80", "-y", "24"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        let tabs = session.model.tabs(in: sid)
        try #require(tabs.count == 1)
        try await session.select(windowID: tabs[0].windowID)

        let hosting = NSHostingView(rootView: ContentView(session: session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        let before = try #require(await pollForTerminalView(in: hosting, present: true),
                                  "precondition failed: no terminal could be found in the host even while connected")

        try harness.cli(["kill-server"])
        try #require(await waitForDisconnect(session), "precondition failed: the connection was not recognized as dead")
        #expect(await pollForTerminalView(in: hosting, present: false) == nil,
                "the connection dropped but the terminal area still holds its place: the recovery panel did not move up")

        // Following the guidance the user recreates the session and clicks "Reconnect".
        try harness.cli(["new-session", "-d", "-s", "fresh", "-x", "80", "-y", "24"])
        await session.reconnect()
        let freshSid = try #require(session.model.selectedSessionID)
        try await session.select(windowID: try #require(session.model.tabs(in: freshSid).first).windowID)

        let after = try #require(await pollForTerminalView(in: hosting, present: true),
                                 "the terminal did not come back after reconnect: the recovery panel keeps occupying the terminal area")
        #expect(after !== before, "after reconnect the terminal view from before the disconnect was reused (§13: never share terminal state)")
        window.close()
        await session.shutdown()
    }

    /// Polls for the **presence or absence** of a `TerminalView` in the host view tree.
    /// - Parameter present: true = wait for it to appear (returns the instance found), false = wait for it to disappear
    ///   (returns nil once gone). Both are "wait for one state change", so both poll rather than use a fixed
    ///   sleep; on `present: false` timeout it returns the instance that is **still there**, and the assertion turns red on it.
    private func pollForTerminalView(in hosting: NSView, present: Bool) async -> TerminalView? {
        for _ in 0..<50 {
            hosting.layoutSubtreeIfNeeded()
            let found = findTerminalView(in: hosting)
            if (found != nil) == present { return found }
            try? await Task.sleep(for: .milliseconds(100))
        }
        hosting.layoutSubtreeIfNeeded()
        return findTerminalView(in: hosting)
    }

    /// Same approach as `EpisodeTests.findTerminalView`, duplicated independently
    /// (a self-contained test suite takes priority over DRY, an existing project convention).
    private func findTerminalView(in root: NSView) -> TerminalView? {
        if let terminal = root as? TerminalView { return terminal }
        for sub in root.subviews {
            if let found = findTerminalView(in: sub) { return found }
        }
        return nil
    }

    // MARK: - 3. With no session, give guidance rather than an error

    /// The user ends the last window and then clicks "Reconnect": this is the **most common** path,
    /// and its correct behavior is not an error but guidance (§53 Case 0: Phase 1 does not support creating a
    /// session in the app; go to a terminal and run `tmux new -s <name>`).
    ///
    /// Before the fix `firstSessionName` threw `IMuxSessionError.noSessions` here,
    /// all the way through `start()`; the GUI's `try?` swallowed it and the status stayed at "Connecting…",
    /// with neither an explanation nor a way out.
    @Test("No session at all on reconnect: give a guidance state instead of an error, and reconnecting again still works")
    func reconnectWithoutSessionsGuidesInsteadOfFailing() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "solo", "-x", "80", "-y", "24"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        try #require(session.model.selectedSessionID != nil)

        // Closing the last session = the server exits by itself. The user clicks "Reconnect" at this moment.
        try harness.cli(["kill-server"])
        try #require(await waitForDisconnect(session),
                     "precondition failed: the connection was not recognized as dead")

        await session.reconnect()
        #expect(session.model.status == .noSessions,
                "with no session the guidance state is expected, got \(session.model.status)")
        #expect(session.model.sessions.isEmpty)

        // The guidance only counts if "following it gets you back": create a session, then click again.
        try harness.cli(["new-session", "-d", "-s", "fresh", "-x", "80", "-y", "24"])
        await session.reconnect()
        guard case .connected(let name) = session.model.status else {
            Issue.record("after creating the session per the guidance, reconnect still did not succeed, got \(session.model.status)")
            return
        }
        #expect(name == "fresh")
        #expect(session.model.sessions.count == 1)
        await session.shutdown()
    }

    // MARK: - 4. When the server hangs, do not hang the UI with it

    /// The `list-sessions` before connecting used to run synchronously on the main thread: when the server is frozen it never returns
    /// (measured with SIGSTOP on an isolated socket), the UI hangs permanently with it, and even "Reconnect" cannot be clicked.
    /// Now it has a deadline, and a timeout is written as the `.failed` state.
    @Test("When the server hangs, start returns within the deadline and the status says tmux is not responding")
    func frozenServerDoesNotHangStart() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "frozen", "-x", "80", "-y", "24"])
        let pid = try #require(Int32(try harness.cli(["display-message", "-p", "#{pid}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        kill(pid, SIGSTOP)
        // Restore first, then hand over to the harness for teardown: a stopped server makes kill-server hang. defers run in reverse order.
        defer { kill(pid, SIGCONT) }

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux,
                                  commandTimeout: .milliseconds(500))
        session.bind(sink: RecordingSink())
        final class Flag { var done = false }
        let flag = Flag()
        let task = Task { @MainActor in
            try? await session.start()
            flag.done = true
        }
        for _ in 0..<100 where !flag.done {
            try await Task.sleep(for: .milliseconds(50))
        }
        if !flag.done { task.cancel() }
        #expect(flag.done, "start() did not return within 5 seconds: stuck on a synchronous call to a frozen server")
        guard case .failed(let message) = session.model.status else {
            Issue.record("status should be .failed, got \(session.model.status)")
            return
        }
        #expect(message.contains("isn't responding"), "got: \(message)")
    }
}

/// The guidance text for the disconnected state is pure logic and needs no tmux.
@Suite("Recovery panel wording criteria")
struct RecoveryPromptTests {
    @Test("While the connection is healthy the terminal area does not give way")
    func healthyStatesShowTheTerminal() {
        #expect(RecoveryPrompt(status: .idle) == nil)
        #expect(RecoveryPrompt(status: .connecting) == nil)
        #expect(RecoveryPrompt(status: .connected(sessionName: "t")) == nil)
    }

    /// The three disconnect situations have different fixes, and the panel must say different things; this is exactly why
    /// `ConnectionStatus` splits them into three cases.
    @Test("With no session, the way out is creating one in the app, not a bare error")
    func noSessionsGuidesToCreateOne() throws {
        let prompt = try #require(RecoveryPrompt(status: .noSessions))
        #expect(prompt.offersNewSession)
        #expect(!prompt.offersRetry, "reconnecting still finds no sessions; sessions created elsewhere are detected automatically when returning to iMux")
        #expect(prompt.command == nil, "if it can be created in the app, the user should not be sent to type a command in a terminal")
        #expect(!prompt.title.contains("Failed"))
    }

    @Test("Connection failure and tmux unavailable each keep their own explanation, and neither offers a create-session command")
    func failureStatesKeepTheirOwnMessage() throws {
        let failed = try #require(RecoveryPrompt(status: .failed("Lost connection to tmux (server exited)")))
        #expect(failed.detail.contains("server exited"))
        #expect(failed.command == nil)
        #expect(!failed.offersNewSession)
        #expect(failed.offersRetry)

        // The tmux-unavailable screen offers install / upgrade tmux commands (not create-session ones); details in TmuxSetupTests.
        let unavailable = try #require(RecoveryPrompt(status: .tmuxUnavailable(
            TmuxProblem(.tooOld(version: "2.8", path: "/usr/bin/tmux"), homebrew: "/opt/homebrew/bin/brew"))))
        #expect(unavailable.detail.contains("3.3") && unavailable.detail.contains("2.8"))
        #expect(unavailable.command == "brew install tmux")
        #expect(!unavailable.offersNewSession)
    }
}
