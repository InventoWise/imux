import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// Visibility-driven subscription (§13 "pay only for what is visible") and M8 "invisible panes have zero traffic in the steady state".
///
/// Split out of `TabFlowTests`: that file had grown to 937 lines, past this project's hard limit of 800 lines.
/// The split is by **topic**, not by line count: what stays in `TabFlowTests` is "how the tab thing works
/// in the UI" (add/delete/rename, lazy focus, reconciliation, external sync), and what moved here is the orthogonal invariant
/// "which panes should be receiving their stream": it has a whole set of probing tools of its own (`evaluatingEchoCommand`
/// avoids echo confusion, `waitForShellReady` waits for the prompt), and its own record of pitfalls.
///
/// `Harness` and `RecordingSink` are copied from `TabFlowTests` (including the one place that pins the UTF-8 locale),
/// with no shared piece extracted: a self-contained test suite takes priority over DRY, an existing project convention.
@Suite("Visibility-driven subscription and M8", .serialized, .tmux(.session))
@MainActor
struct VisibilitySubscriptionTests {
    final class RecordingSink: TerminalSink {
        var fed: [UInt8] = []
        func feed(_ bytes: [UInt8]) { fed.append(contentsOf: bytes) }
        func resize(cols: Int, rows: Int) {}
        var text: String { String(decoding: fed, as: UTF8.self) }
    }

    /// Isolated socket: never touch the user's default server.
    /// Same as EpisodeTests.Harness, deliberately duplicated: a self-contained test suite takes priority over DRY
    /// (existing project convention). **One difference**: here the tmux process is explicitly pinned to a UTF-8 locale.
    ///
    /// The reason (corrected once; the original explanation was wrong): storing non-ASCII characters **has always worked**
    /// since the locale on the writing side has no effect on the stored bytes, and a client in the C locale still writes Chinese text
    /// into tmux verbatim. What decides whether you see Chinese text or `______` is whether **the client that initiates the read**
    /// has declared UTF-8: tmux's format expansion, for a client that has not declared it, turns every non-ASCII
    /// byte into `_` (vis). That is: the locale is pinned here so that **the values read back by the `cli` calls below**
    /// do not depend on "whether the shell running the tests has LANG set".
    /// (An earlier version said "depends on the locale of the tmux server process": a measured matrix disproved it:
    /// with the server started under the C locale and a UTF-8 client reading, you still get Chinese text. This misunderstanding is exactly why defect B
    /// slipped under this test: the rename adversarial test of the time (now
    /// `SessionOpsTests.renameEscapesFormatSyntax`) read back "中文标签" through the locale-pinned `cli`,
    /// whereas production code goes through a `tmux -CC` subprocess whose environment was never set.
    /// For the production-side fix see `TmuxCore.TmuxLocale`.)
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
            var env = ProcessInfo.processInfo.environment
            env["LANG"] = "en_US.UTF-8"
            env["LC_ALL"] = "en_US.UTF-8"
            process.environment = env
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
                    "[VisibilitySubscriptionTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }
    }

    // MARK: - Visibility-driven subscription (§13) and the residual window (T2 review I2)

    /// Builds an echo command "whose output contains the marker, but whose typed command text itself does not".
    ///
    /// A pitfall (hit while measuring in this task, recorded here to avoid repeating it): tmux echoes typed characters
    /// onto the screen as they are (the shell's line-editing echo), and if you directly
    /// `send-keys "echo MARKER" "Enter"`, "MARKER" has already appeared on screen as **typed text** before the command
    /// actually runs. In a black-box test a plain `text.contains(marker)`
    /// cannot tell whether the hit is the typed echo or the output after the command really ran: for an assertion such as "output produced while hidden is
    /// brought back by capture", this confusion lets the test pass even when the mechanism under test does not work at all (reproduced in the probing phase:
    /// putting a large backlog and the tail marker into one single `send-keys` made "marker has arrived" report true
    /// before select had done any rebuild, because what was read was the just-typed, not yet executed command line
    /// itself).
    /// Split the marker with an arithmetic expression: what is typed is an unevaluated expression, and only after the shell has really run
    /// `echo` does the sum (= the marker) appear on screen as **output**.
    private func evaluatingEchoCommand(prefix: String) -> (command: String, marker: String) {
        let salt = Int.random(in: 10000...99999)
        return (command: "echo \(prefix)$((\(salt)+1))", marker: "\(prefix)\(salt + 1)")
    }

    /// Waits until the shell of a freshly created pane is really ready (the first prompt appears).
    ///
    /// A pitfall (hit while measuring in this task): the default shell on this machine does not start instantly (complex
    /// rc files/plugins); from `new-session`/`new-window` returning to the shell first
    /// printing a prompt, measured, it fluctuates between tens of milliseconds and nearly a second. If `send-keys` is sent without waiting,
    /// the typed bytes quietly queue in the kernel pty buffer until the shell really comes up and reads
    /// and executes them: that is not a loss as such, but it miscalculates the starting point of fixed-observation-window assertions about "what happened while the stream was off":
    /// the earlier part of the window is spent waiting for the shell to start rather than on
    /// observing the behavior actually under test, and the later timing judgments are skewed as a whole.
    /// Another trap: `capture-pane -p` on an all-blank pane returns not an empty string but
    /// blank lines made of several `\n`: it must be trimmed before judging "is there any content",
    /// otherwise the first poll passes as a false positive.
    /// This is an arrival assertion (waiting for a state that will certainly occur), so it polls rather than using a fixed sleep.
    private func waitForShellReady(harness: Harness, pane: String) async throws {
        for _ in 0..<50 {
            let captured = try harness.cli(["capture-pane", "-p", "-t", pane])
            if !captured.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// §13 "pay only for what is visible": output of a hidden window is really blocked by `-A off`: it is
    /// stream-off at the protocol layer, not just the client filtering by pane; after switching back, the capture rebuild brings back the
    /// output that was missed.
    ///
    /// The structure deliberately makes %0 visible first and then switches away: only then is it the "previously visible pane" in `beginEpisode`
    /// and does it really receive `-A '%0:off'`. If you select only tabs[0] once
    /// and send content straight to tabs[1] as the "hidden window", tabs[1] was never selected
    /// and never became the "previous one", so `-A off` was never sent to it at all: what that measures is only
    /// the pane guard of `PaneController.handleOutput` at work, not `-A off` itself
    /// (the latter is the business of the M8 sweep deleted in Phase 4a, and the two must not be confused).
    /// **The criterion flipped in Phase 4a.** It used to assert "output of a hidden window is blocked by -A off",
    /// and now it asserts that it **arrives as usual**: the sweep is deleted (T0 measured: stream-off and activity detection are mutually exclusive,
    /// see `IMuxSession+Episode.sweepIsGone`).
    ///
    /// The half that did not flip must still be guarded: **bytes of another window must never enter the current episode's
    /// renderer**. That is the group's routing guard and has nothing to do with whether the stream is off; if it breaks, it means "seeing B's content
    /// in A's terminal".

    /// Waits for a window to be marked "has output you have not seen".
    ///
    /// **An arrival assertion must poll.** The first version stuffed it into the fixed 800ms window
    /// meant for absence assertions: green when run in isolation, red in a full run, exactly the anti-pattern this project has corrected again and again
    /// (poll for arrival, use a fixed window only for absence).
    @MainActor
    private func waitForUnseen(_ session: IMuxSession, _ windowID: String) async throws -> Bool {
        for _ in 0..<60 {
            if session.activity.hasUnseen(windowID) { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    @Test("A hidden window still streams, but its bytes do not enter the current episode, and after switching back capture rebuilds")
    func hiddenWindowStreamsWithoutLeaking() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-a", "-t", "t:{end}"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        let sink = RecordingSink()
        session.bind(sink: sink)
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        let tabs = session.model.tabs(in: sid)
        try #require(tabs.count == 2)

        try await session.select(windowID: tabs[0].windowID)   // %0 is visible, no -A has happened yet
        // Wait for %0's shell to be really ready, then start the "hide then send" sequence: see the doc comment of
        // waitForShellReady; this is a real pitfall hit while measuring in this task.
        try await waitForShellReady(harness: harness, pane: "%0")
        try await session.select(windowID: tabs[1].windowID)   // beginEpisode sends -A '%0:off'

        let (cmd, marker) = evaluatingEchoCommand(prefix: "HIDDEN_")
        try harness.cli(["send-keys", "-t", "%0", cmd, "Enter"])

        // The precondition + the main assertion are both of "absence" nature -> fixed observation window (existing project convention:
        // assert arrival by polling, assert absence with a fixed window).
        try await Task.sleep(for: .milliseconds(800))

        #expect(!sink.text.contains(marker),
                "output of a hidden pane must not enter the renderer of the visible episode")

        // The brief's original criterion used `sink.fed.count == before` to approximate "no new bytes while the stream is off"
        // which is unreliable: the pane visible at the moment (%1, a freshly created shell) may itself
        // produce bytes within this observation window (prompt redraws, async prompt plugins, ...),
        // which has nothing to do with whether the hidden pane was really switched off, and it would turn the test into a matter of luck.
        // Replaced with the corroborating technique used in T0/T2: a one-shot `capture-pane` that never subscribed to the control protocol
        // reads tmux's internal grid directly: it does not go through any client's
        // subscription state at all and can prove whether tmux really stopped reading this pane's pty, rather than the
        // client merely filtering the bytes out. This is a stronger and more targeted criterion than a byte count.
        let grid = try harness.cli(["capture-pane", "-p", "-t", "%0"])
        #expect(grid.contains(marker), """
            tmux's internal grid has no new content for this pane, which means its stream is still off. \
            The whole premise of the activity badge is "the pty of a background pane is still being read"; once this goes red the badge is necessarily dead
            """)
        // The positive criterion of the badge: the background window is marked "has output you have not seen". Arrival -> poll.
        #expect(try await waitForUnseen(session, tabs[0].windowID),
                "the background window was not marked, got \(session.activity.unseen)")
        #expect(!session.activity.hasUnseen(tabs[1].windowID),
                "the window being viewed must not be marked")

        // Switch back: a brand-new sink, verify the rebuild brings back the missed output.
        //
        // Combined with T2 review I2 this criterion carries flaky risk: if this marker happens to land in the window between
        // the capture snapshot S and endRestore E, it is dropped by the feedOpen gate
        // and does not appear in the new sink. Measured by running this test 5 rounds in a row + more than 10 rounds of standalone probing
        // (see the task report): a single-line small marker never fell into the (S,E) window: between `-A on` and
        // the subsequent capture there is no suspension point other than one round trip of drainCommands, and
        // a single line of content is not split across two pty reads. What really can hit this window is the large
        // backlog scenario, see `largeBacklogLossIsAlwaysAccountedFor` below.
        let sink1 = RecordingSink()
        session.bind(sink: sink1)
        try await session.select(windowID: tabs[0].windowID)
        #expect(sink1.text.contains(marker), "after switching, the missed output should be visible through the rebuild")
        await session.shutdown()
    }

    /// T2 review I2: after `-A on` tmux resumes reading the pty, but draining the backlog happens in its own
    /// event loop, and the command's response coming back does not mean the grid has caught up. A `%output` arriving between the instant S
    /// when capture takes its snapshot and the instant E of `endRestore()` is neither in the
    /// snapshot nor kept by the feedOpen gate, which drops it: only `withheldWhileRestoring` is incremented
    /// and the content is truly lost. T2 decided not to fix it (changing to "buffer during rebuild and replay" would apply the bytes of the [on, S] interval
    /// twice, see the comment in `completeEpisode`), and left the executable criterion
    /// to T6.
    ///
    /// The criterion cannot just look at `withheldWhileRestoring > 0`: the barrier fix of C1 widens the
    /// `[on, capture]` interval (after the stream is on, one round trip must pass before capture). This task
    /// measured (10+ rounds, probes at the 200k~800k-line scale, plus 5 consecutive runs of this test itself)
    /// and confirmed that this counter is **often** > 0 (about half of the runs), yet no real content loss was ever
    /// observed (every number from 1..N arrived intact): the counter alone no longer carries
    /// information, which agrees completely with T2's report.
    ///
    /// The real criterion is an **implication**: tail marker missing => withheldWhileRestoring > 0.
    /// The converse is not required: when the marker is present, whether the counter is > 0 is fine either way (it mostly will be, harmless
    /// double counting of the [on, S] interval). This implication holds whether or not this run actually
    /// hit the (S, E) window, with no reliance on luck: if it hit, the implication verifies that "this loss was
    /// accounted for and did not vanish silently"; if it did not, neither side of the implication fires and it holds trivially:
    /// this is the strongest criterion currently possible for this known, unfixed residual window, and it is falsifiable too:
    /// if the counter itself gets broken one day (say the drop path misses a count), this test
    /// turns red when it hits the window.
    @Test("Large output while hidden: a real loss must be accounted for by withheldWhileRestoring")
    func largeBacklogLossIsAlwaysAccountedFor() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-a", "-t", "t:{end}"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        let tabs = session.model.tabs(in: sid)
        try #require(tabs.count == 2)

        try await session.select(windowID: tabs[0].windowID)
        try await session.select(windowID: tabs[1].windowID)   // sends -A '%0:off'

        // While hidden, pile up a backlog large enough to burst the kernel pty buffer and span multiple tmux reads:
        // the scale suggested by the T2 review is seq 1 200000; the probing phase of this task measured
        // the 200k and 800k scales and the hit probability did not change noticeably with the line count (the loss window occurs
        // at the very early stage when the backlog has just begun to drain, independent of the total), so 50k lines are used here to trade for
        // test speed.
        let (tailCmd, tailMarker) = evaluatingEchoCommand(prefix: "TAIL")
        try harness.cli(["send-keys", "-t", "%0", "seq 1 50000; \(tailCmd)", "Enter"])

        let backSink = RecordingSink()
        session.bind(sink: backSink)
        try await session.select(windowID: tabs[0].windowID)

        // Arrival assertion (polling, generous timeout): draining a 50k-line backlog needs several
        // tmux pty reads + pushes and is not instantaneous (measured in the probing phase at about 0.2~0.8 seconds).
        var tailArrived = false
        for _ in 0..<150 {
            if backSink.text.contains(tailMarker) { tailArrived = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }

        if tailArrived {
            // The happy path must have teeth too. The review found that the original asserted only inside the `!tailArrived` branch,
            // which by the comment's own account is the minority case: so a test named "large output" ran **not a single assertion**
            // in most runs, was bound to be green after 15 seconds, and could not fail because of loss of large output. The tail marker arriving proves only that "the last line"
            // arrived; what really needs proving is that the backlog piled up while hidden was brought back by the capture rebuild. Take the last
            // 11 lines before the tail marker: at 80 columns a 5-digit number does not wrap, a 24-line screen holds them, and `historyLines`
            // (2000) is more than enough, so they **must** all be present.
            for n in 49990...50000 {
                #expect(backSink.text.contains("\(n)"),
                        "the tail marker arrived, but line \(n) of the backlog was not brought back by the rebuild: capture caught only the tail")
            }
        } else {
            // It hit the (S, E) window and the tail marker really was lost: the implication must hold: the loss
            // must be counted, and cannot be a silent disappearance with no signal at all (that would be a new defect worse than I2:
            // not even a diagnostic signal).
            #expect(session.paneController.withheldWhileRestoring > 0,
                    "the tail marker did not arrive within 15 seconds, yet withheldWhileRestoring is 0: the content vanished silently with no diagnostic signal, which is worse than the known I2 gap")
        }
        await session.shutdown()
    }
}
