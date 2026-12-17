import Foundation
import TmuxTestSupport
import SwiftTerm
import SwiftUI
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// An episode = one "looking at some window". Design doc §13: every visible pane owns an independent
/// renderer state and never shares terminal state — so switching windows must swap a whole new
/// PaneController + render target, rather than reusing the same one (the Phase 1 approach, whose cost was
/// the kitty keyboard protocol state leaking across sessions).
@Suite("Episode lifecycle", .serialized, .tmux(.session))
@MainActor
struct EpisodeTests {
    final class RecordingSink: TerminalSink {
        var fed: [UInt8] = []
        func feed(_ bytes: [UInt8]) { fed.append(contentsOf: bytes) }
        func resize(cols: Int, rows: Int) {}
        var text: String { String(decoding: fed, as: UTF8.self) }
    }

    /// Isolated socket — never touch the user's default server.
    /// Same as AttachFlowTests.Harness, deliberately copied:
    /// a self-contained test suite takes priority over DRY (existing convention in this project).
    private struct Harness {
        let socket: String
        let tmux: String

        init() throws {
            socket = "imux-ui-\(UUID().uuidString.prefix(8))"
            tmux = try TmuxDiscovery.find().path
        }

        /// Throws on non-zero exit and carries stderr along.
        ///
        /// This was hit in measurement in this project: `new-window -t t` on a session with no attached client
        /// fails with exit 1 (`create window failed: index N in use`,
        /// this pitfall was recorded in the T0 probe report), and the old implementation **neither looked at `terminationStatus`
        /// nor stopped sending stderr into `nullDevice`** — the second window was never created in the first place,
        /// the test silently ran on a broken premise, and finally went out of bounds on `tabs[1]`,
        /// crashing the whole test process (the root cause of the 42% failure rate in the T7 report).
        /// A harness that swallows exit codes is a pit every future test would fall into, so it cannot stay.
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
            // Read stdout clean before waitUntilExit: the other way around deadlocks when the output exceeds the pipe buffer
            // (`capture-pane -p` on a large screen really does exceed it).
            //
            // **Known boundary** (assessed, deliberately not fixed): here we drain stdout then stderr in sequence,
            // and the reverse has a mirror-image deadlock — when the child fills its ~64KB stderr buffer while
            // not closing stdout, we are stuck reading stdout and it is stuck writing stderr. The tmux CLI cannot trigger
            // it (stderr is a single line of error text), so it is not worth introducing concurrent draining
            // (each of the 5 harness copies would need a box of cross-thread mutable state).
            // **If you stuff a command that spews to stderr into this harness** (custom scripts,
            // high-verbosity switches), first change this to concurrent draining.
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
                    "[EpisodeTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }
    }

    /// Switching window = switching episode: the controller is a new instance, the old one no longer receives any output.
    @Test("switching window creates a brand-new episode, the old episode is fully retired")
    func switchingWindowsCreatesFreshEpisode() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-a", "-t", "t:{end}"])
        try harness.cli(["send-keys", "-t", "%0", "echo IN_W0", "Enter"])
        try harness.cli(["send-keys", "-t", "%1", "echo IN_W1", "Enter"])
        try await Task.sleep(for: .milliseconds(700))

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        let sink0 = RecordingSink()
        session.bind(sink: sink0)
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        let tabs = session.model.tabs(in: sid)
        try #require(tabs.count == 2)

        try await session.select(windowID: tabs[0].windowID)
        let controller0 = session.paneController
        #expect(sink0.text.contains("IN_W0"))

        let sink1 = RecordingSink()
        session.bind(sink: sink1)
        try await session.select(windowID: tabs[1].windowID)
        #expect(session.paneController !== controller0, "the episode must be a new instance")
        #expect(sink1.text.contains("IN_W1"))
        #expect(!sink1.text.contains("IN_W0"), "the new episode got the old window's screen mixed in")
        #expect(controller0.paneID == nil, "the old episode should already be detached")
        await session.shutdown()
    }

    /// Command FIFO: `enqueue` is a single-consumer pipe, the command that goes in first must reach tmux first.
    /// T4's lazy focus (selecting the window must precede the input bytes) is built entirely on this.
    ///
    /// Verified by "the target of the later command is created by the earlier one": once the order is reversed,
    /// `t:fifo-target` cannot resolve a window (measured: reports "can't find window"), and the bytes never show up.
    /// The brief originally used "select-window first, then send-keys -t %0", but that send-keys is
    /// pane-targeted, and lands on %0 even if the order is scrambled — it has no discriminating power.
    @Test("enqueue guarantees command order: a target created by the earlier command is usable by the later one")
    func enqueueKeepsCommandOrder() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-a", "-t", "t:{end}"])          // active becomes @1

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        // An unguarded subscript would crash the **whole test process**, ruining the signal of all other tests — the precondition occasionally
        // not holding (`new-window` failing silently, creating only 1 window) really has happened
        // (the 42% failure rate in the T7 report). **It is not the snapshot pipeline seeing too few windows**: the ground-truth re-check
        // showed the model matched tmux in all 40/40 rounds, see "independent re-check" in docs/phase2-notes.md.
        // #require downgrades it to a readable failure.
        let tabs = session.model.tabs(in: sid)
        try #require(tabs.count == 2)
        let w0 = tabs[0]
        try await session.select(windowID: w0.windowID)      // look at @0 (active is still @1)

        session.testEnqueue("rename-window -t \(w0.windowID) fifo-target")
        session.testEnqueue(
            TmuxInput.rawCommand(Array("echo ORDERED\r".utf8), pane: "t:fifo-target"))

        var landed = false
        for _ in 0..<50 where !landed {
            try await Task.sleep(for: .milliseconds(100))
            landed = try harness.cli(["capture-pane", "-p", "-t", "%0"]).contains("ORDERED")
        }
        #expect(landed, "the bytes did not land — the order of rename and send was scrambled")
        await session.shutdown()
    }

    /// Generation guard: on rapid consecutive switches, an old `select` that resumes late must exit in place.
    ///
    /// It blocks a **different** class of problem from the double guard: the double guard prevents "an old closure polluting the new episode",
    /// and here it prevents "an old select knocking out the new episode" — when the old select resumes it re-reads the
    /// `selectedWindowID` that already points to B, then starts another episode for B and tears down and rebuilds the one just built
    /// (new controller, new view, another full-screen capture), and the user sees a flash.
    @Test("on rapid consecutive switches, a late-resuming old select does not knock out the new episode")
    func staleSelectDoesNotSupersedeTheNewEpisode() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "alpha", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-a", "-t", "alpha:{end}"])
        try harness.cli(["new-session", "-d", "-s", "beta", "-x", "80", "-y", "24"])

        // Deliberately not bound: with no sink `select(windowID:)` returns right after beginEpisode,
        // with no suspension point throughout — so "my episode is already in place" is a deterministic moment,
        // rather than a race against stale.
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let alpha = try #require(session.model.sessions.first { $0.name == "alpha" })
        let beta = try #require(session.model.sessions.first { $0.name == "beta" })
        let alphaTabs = session.model.tabs(in: alpha.sessionID)
        try #require(alphaTabs.count == 2)

        final class Flag { var finished = false }
        let flag = Flag()
        let stale = Task { @MainActor in
            try? await session.select(sessionID: beta.sessionID)
            flag.finished = true
        }
        // Wait until stale really gets into select (selectedSessionID is written synchronously before the first suspension point;
        // after bootstrap it was alpha, so "becoming beta" is a clean signal).
        // Must spin with yield rather than sleep: sleep yields the main thread for long enough that
        // stale runs the whole select to the end and the criterion is void (measured: 5ms is enough for it to finish).
        // yield only lets it advance to the first real suspension point — a tmux round trip, which it cannot finish.
        for _ in 0..<1000 where session.model.selectedSessionID != beta.sessionID {
            await Task.yield()
        }
        try #require(session.model.selectedSessionID == beta.sessionID)
        try #require(!flag.finished, "the stale select already finished, this test's criterion does not hold")

        // The user clicks alpha's second tab at this moment.
        try await session.select(windowID: alphaTabs[1].windowID)
        let live = session.paneController

        _ = await stale.value
        // "The new episode was not knocked out" is an absence assertion, so give it a fixed observation window.
        try await Task.sleep(for: .milliseconds(300))
        #expect(session.paneController === live,
                "the late-resuming old select started another episode and tore down and rebuilt the one just built")
        await session.shutdown()
    }

    /// The idempotence guard must recognize the episode's **identity**, not just look at "whether the current controller has adopted".
    ///
    /// On the GUI path the sink is late: episode A's `onSinkBound` may well run only after episode B
    /// has taken over, when B has not adopted yet. A guard using only `paneController.paneID == nil`
    /// (the brief's original text) would let this late callback through and install A's pane into B's controller —
    /// the user switches to tab 2 and sees tab 1's screen.
    @Test("a retired episode's late callback does not pollute the new episode")
    func lateCallbackFromRetiredEpisodeIsIgnored() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-a", "-t", "t:{end}"])
        try harness.cli(["send-keys", "-t", "%0", "echo IN_W0", "Enter"])
        try harness.cli(["send-keys", "-t", "%1", "echo IN_W1", "Enter"])
        try await Task.sleep(for: .milliseconds(700))

        // Deliberately not bound: simulate the GUI — the sink is handed over by the view only later.
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        let tabs = session.model.tabs(in: sid)
        try #require(tabs.count == 2)

        try await session.select(windowID: tabs[0].windowID)
        let retired = session.paneController                 // episode A, the sink is not in place yet
        try await session.select(windowID: tabs[1].windowID)
        let live = session.paneController                    // episode B takes over
        #expect(live !== retired)

        // Only now does A's view belatedly bind the sink → triggers A's onSinkBound.
        let retiredSink = RecordingSink()
        retired.bind(sink: retiredSink)
        // "The retired callback did not pollute the live one" is an absence assertion, so only a fixed observation window can be given.
        try await Task.sleep(for: .milliseconds(400))
        // Since Phase 3 the observation point changed: adopt now happens inside `PaneGroupController.apply`,
        // created together with the controller, so "the live one has not adopted yet" is no longer a usable criterion —
        // it has claimed its own pane from birth. What must be guarded has not changed a word: the retired callback must never
        // rebuild A's screen into any sink, nor make the live controller be recognized as A's pane.
        let ownPane = session.model.activePane(inWindow: tabs[1].windowID)?.paneID
        #expect(live.paneID == ownPane,
                "the live controller was claimed as another pane: \(String(describing: live.paneID))")
        #expect(retiredSink.fed.isEmpty, "the retired episode is still rebuilding the screen into the renderer")

        // Rebuild only after B's own sink is in place, and what it gets must be B's pane.
        let liveSink = RecordingSink()
        live.bind(sink: liveSink)
        // What is polled is **the screen arriving**, not paneID: adopt is only the first step of the rebuild, and between it and capture
        // there are still the stream-opening barrier and a tmux round trip; watching paneID would exit early.
        for _ in 0..<50 where !liveSink.text.contains("IN_W1") {
            try await Task.sleep(for: .milliseconds(100))
        }
        let expected = try #require(session.model.activePane(inWindow: tabs[1].windowID))
        #expect(live.paneID == expected.paneID)
        #expect(liveSink.text.contains("IN_W1"))
        #expect(!liveSink.text.contains("IN_W0"), "the new episode got the old window's screen mixed in")
        await session.shutdown()
    }

    /// Same form as InterceptorDispatchTests.findTerminalView, copied here independently
    /// — a self-contained test suite takes priority over DRY (existing convention in this project, see the comment on Harness).
    /// The purpose is different too: that one verifies "can a TerminalView be found in the host", this one additionally compares
    /// whether **the same host** produces the same NSView instance across two episodes.
    private func findTerminalView(in root: NSView) -> TerminalView? {
        if let terminal = root as? TerminalView { return terminal }
        for sub in root.subviews {
            if let found = findTerminalView(in: sub) { return found }
        }
        return nil
    }

    /// Poll until a TerminalView that is "not previous" appears in the host view tree; return nil on timeout.
    ///
    /// Assertion arrival must use polling, not a fixed sleep and then another check — this project has already
    /// paid for fixed sleeps with 4 flaky tests. A diagnostic run also verified here:
    /// the moment `layoutSubtreeIfNeeded()` returns, the Box count and the new NSView are already
    /// in place, and adding another 300ms of sleep changes the numbers not at all — in other words under this host structure it is
    /// synchronous. But "observed to be synchronous once" cannot be taken as proof of "synchronous forever"; polling is the only form that does justice to
    /// this criterion: in most cases the first check hits, so there is no real extra wait.
    private func pollForNewTerminalView(
        in hosting: NSView, notEqualTo previous: TerminalView?
    ) async throws -> TerminalView? {
        for _ in 0..<50 {
            hosting.layoutSubtreeIfNeeded()
            if let current = findTerminalView(in: hosting), current !== previous {
                return current
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    /// spec §8.2: when .id() swaps the instance dismantleNSView must run —
    /// the event monitor teardown and the Box release both hang on it.
    ///
    /// The criterion deliberately stacks two layers, see "weak point 1" in the T3 report for the reason:
    /// - `Box.liveCount`/`totalMakeCount` is process-level global static state — `swift test`
    ///   runs in the same process, and other suites such as `InterceptorDispatchTests` also on the spot
    ///   build `IMuxTerminalView`; which runs first and whether it has been dismantled is outside this test's control.
    ///   So we can only look at the **delta before and after this operation**, not assert absolute values — that would make the test result
    ///   depend on execution order, a hidden source of flakiness.
    /// - The baseline must be taken after "episode A has stably taken over", not at the moment the host was just created and
    ///   no window has been selected yet: `IMuxSession.init()` creates a placeholder
    ///   `PaneController` for the view to bind, which has its own `.id()`, and the first
    ///   `layoutSubtreeIfNeeded()` already triggers a round of make for it. An early version of this
    ///   test took the baseline before this step, counting the transition "placeholder controller replaced by episode A"
    ///   into the delta of the "first episode", and the assertion failed in measurement — not a problem in the product code,
    ///   the assertion miscounted the window to observe. Now only the **episode A → episode B**
    ///   transition is measured; all other make/dismantle activity happens before the baseline and is not counted.
    /// - The point of `totalMakeCount` (increase only, never decrease) existing separately: if SwiftUI never triggered a new round of make/dismantle for
    ///   the `.id()` change (the old view reused in place, nothing
    ///   happened), the delta of `liveCount` would be 0, indistinguishable from "one correct round of dismantle+make, net
    ///   also 0". The delta of `totalMakeCount` must be exactly 1, and together with
    ///   the NSView identity comparison of `pollForNewTerminalView` it tells "really swapped one round" apart from
    ///   "nothing happened".
    /// - The hardest signal is the identity comparison of the **actual NSView instance** caught by `pollForNewTerminalView`:
    ///   it looks only at this host's own view subtree, completely unrelated to other suites' global state,
    ///   with no possibility of cross-suite pollution — it is the only evidence of "the old view really retired, the new view really took over"
    ///   that does not rely on process-level shared state; "cannot find a different instance" is built straight into the polling's termination
    ///   condition (a timeout fails `#require`), so no extra identity assertion is needed.
    @Test("when the episode switches the old view is dismantled and the new view is created")
    func episodeSwapRunsDismantleAndMake() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-a", "-t", "t:{end}"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        let tabs = session.model.tabs(in: sid)
        // This test is the scene of the array out-of-bounds crash in the T7 report (`tabs[1]`). Its sibling tests all have
        // this guard, only it missed it, so the same scenario "the snapshot sees only 1 window" elsewhere
        // is a readable failure and here it crashes the whole test process.
        try #require(tabs.count == 2)

        let hosting = NSHostingView(rootView: ContentView(session: session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        // Episode A: swap the placeholder controller of IMuxSession.init() for an episode that really looks at some
        // window. This step itself also triggers a round of make/dismantle (the placeholder
        // controller retires), but that is not the transition this test verifies, so let it settle first.
        try await session.select(windowID: tabs[0].windowID)
        let terminal1 = try #require(
            await pollForNewTerminalView(in: hosting, notEqualTo: nil),
            "no TerminalView can be found in the host after episode A took over — makeNSView did not run")

        // Start measuring only from here: the baseline is taken at the moment "episode A has stably taken over",
        // and what is measured next is this one real transition episode A → episode B.
        let baselineLive = IMuxTerminalView.Box.liveCount
        let baselineMakes = IMuxTerminalView.Box.totalMakeCount

        try await session.select(windowID: tabs[1].windowID)
        // notEqualTo: terminal1 already builds the assertion "the NSView instance must change after switching episode"
        // into the polling's termination condition itself — if no different instance is found it waits until timeout and
        // #require fails, so no separate #expect(terminal1 !== terminal2) is needed.
        // A completely black UI is exactly the consequence of the timeout here: the new controller never gets bind(sink:).
        _ = try #require(
            await pollForNewTerminalView(in: hosting, notEqualTo: terminal1),
            "no new TerminalView different from episode A can be found in the host after episode B took over")

        let makeDelta = IMuxTerminalView.Box.totalMakeCount - baselineMakes
        #expect(makeDelta == 1, "switching episode should trigger exactly one new makeNSView, got \(makeDelta)")

        // Poll rather than sleep a fixed value: dismantle happens in the next layout pass, and how long "the next pass" takes
        // depends on the machine. A timeout is a failure, never a silent pass.
        var liveDelta = IMuxTerminalView.Box.liveCount - baselineLive
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while liveDelta != 0, ContinuousClock.now < deadline {
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
            liveDelta = IMuxTerminalView.Box.liveCount - baselineLive
        }
        #expect(liveDelta == 0,
                "the old Box that left the grid was not dismantled (net change should be 0: one out, one in), got \(liveDelta)")
        window.close()
        await session.shutdown()
    }
}
