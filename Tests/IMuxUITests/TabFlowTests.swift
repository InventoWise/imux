import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// Window flow (spec §49): D1 lazy focus, episode reconciliation on external changes, selection across sessions.
///
/// The three window add/delete/rename methods (`createWindow` / `renameWindow` / `closeWindow`)
/// have had no callers in Sources for a long time, and on 2026-10-24 they were deleted together with the tests that covered only them;
/// the reconciliation of external rename and external kill was merged into `ResizeAndLifecycleTests` and
/// `SingleAxisFlowTests` respectively. The criterion for rename escaping is guarded by `SessionOpsTests.renameEscapesFormatSyntax`
/// (`renameSession` uses the same two layers of escaping).
///
/// The family of "which panes should be receiving their stream" (§13 visibility-driven subscription, the M8 sweep) has moved to
/// `VisibilitySubscriptionTests.swift`: this file had grown to 937 lines, past the hard limit of 800 lines.
/// The split is by topic, not by line count; the reason is written at the top of the new file.
@Suite("Window flow (§49)", .serialized, .tmux(.session))
@MainActor
struct TabFlowTests {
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
                    "[TabFlowTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }
    }

    // MARK: - D1 lazy focus

    /// D1: viewing is not selecting. Switching the viewed tab does not change tmux's active window; typing does.
    @Test("Lazy focus: select-window is sent only on input")
    func lazyFocusSelectsOnlyOnInput() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-a", "-t", "t:{end}"])      // active = @1

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        // An unguarded subscript would crash the whole test process (the out-of-bounds crash reported in T7 was exactly this shape),
        // #require downgrades it to a readable failure.
        let tabs = session.model.tabs(in: sid)
        try #require(tabs.count == 2)
        let w0 = tabs[0]

        try await session.select(windowID: w0.windowID)  // view only
        // "No select-window happened" is an absence assertion -> fixed observation window.
        try await Task.sleep(for: .milliseconds(400))
        let activeAfterView = try harness.cli(
            ["list-windows", "-t", "t", "-F", "#{window_active} #{window_id}"])
        #expect(activeAfterView.contains("1 @1"),
                "merely switching the view must not change the active window, got \(activeAfterView)")

        session.paneController.handleInput(Array("x".utf8))   // first input
        var switched = false
        for _ in 0..<50 {
            let active = try harness.cli(
                ["list-windows", "-t", "t", "-F", "#{window_active} #{window_id}"])
            if active.contains("1 \(w0.windowID)") { switched = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(switched, "after input the active window should switch to the window being viewed")
        await session.shutdown()
    }

    // MARK: - Idempotence: clicking the tab that is already selected

    /// Clicking the tab that is **already selected** must be a zero-cost operation.
    ///
    /// `ContentView`'s `onSelect` is called unconditionally (the tab strip does not know and should not know
    /// "whether this click really changes the window"), so idempotence can only be guaranteed by `performSelect` itself.
    /// Without a guard, one such click would run the whole round of detach -> new PaneController
    /// -> `.id()` changes -> new NSView -> RIS + 2000-line capture rebuild. The cost is concrete:
    /// the first click of a double-click rename would pay for a pointless full-screen rebuild; the third click of a triple-click would pay again (item 7 of the manual acceptance
    /// checklist requires that this must not happen); and an operation that should be zero-cost would reopen
    /// the "keys lost when switching tabs" window.
    ///
    /// The criterion uses three mutually independent observables, and any one moving counts as a rebuild having happened:
    /// the controller instance identity, the selection generation, and whether the sink got the full-screen content fed in again.
    @Test("Clicking the already selected tab does not rebuild the episode")
    func selectingTheAlreadyVisibleWindowIsIdempotent() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-a", "-t", "t:{end}"])
        try harness.cli(["send-keys", "-t", "%0", "echo IDEMPOTENT", "Enter"])
        try await Task.sleep(for: .milliseconds(500))

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        let sink = RecordingSink()
        session.bind(sink: sink)
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        let tabs = session.model.tabs(in: sid)
        try #require(tabs.count == 2)

        try await session.select(windowID: tabs[0].windowID)
        try #require(sink.text.contains("IDEMPOTENT"), "the first select did not even rebuild successfully, the criterion is invalid")
        let controller = session.paneController
        let generation = session.selectionGeneration
        let bytesAfterFirstBuild = sink.fed.count

        // The user clicks the same tab again (the second and third clicks both take this path).
        try await session.select(windowID: tabs[0].windowID)
        try await session.select(windowID: tabs[0].windowID)

        #expect(session.paneController === controller, "clicking the same tab again replaced the episode instance")
        #expect(session.selectionGeneration == generation,
                "clicking the same tab again needlessly bumped the generation \(session.selectionGeneration - generation) times, which would make a real in-flight select stale")
        // A rebuild does RIS first and then floods the whole screen, so the byte count necessarily grows noticeably; the small amount of
        // output from a live pane itself (prompt redraw) does not reach that magnitude, so use a loose upper bound rather than equality.
        let grew = sink.fed.count - bytesAfterFirstBuild
        #expect(grew < 64, "the sink got \(grew) more bytes: it looks like the whole screen was rebuilt again")
        // The model side must not miss a write because the guard was taken either: the selection still points at this window.
        #expect(session.model.selectedWindowID == tabs[0].windowID)
        #expect(session.model.selectedSessionID == sid)
        await session.shutdown()
    }

    // MARK: - Reconciliation of external changes

    /// Reconciliation must be a **fixed point**, and must not excite itself.
    ///
    /// Swapping the episode itself issues commands (`refresh-client -A`, `resize-pane`), and the commands in turn bring
    /// structural events -> a new snapshot -> reconciliation again. If the criterion is not a fixed point, this chain spins on its own:
    /// the user sees the terminal rebuilt over and over (every round fetches a full-screen capture again, the picture flickers),
    /// and no external input can stop it.
    @Test("After reconciliation has swapped the episode once it converges")
    func reconciliationSettlesAfterOneSwap() async throws {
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
        let w1 = tabs[1]
        try await session.select(windowID: w1.windowID)

        let beforeKill = session.selectionGeneration
        try harness.cli(["kill-window", "-t", w1.windowID])

        // First wait for reconciliation to really happen (arrival assertion -> polling).
        var swapped = false
        for _ in 0..<60 {
            if session.selectionGeneration > beforeKill { swapped = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(swapped, "reconciliation did not happen, so there is no basis to discuss convergence")

        // The most load-bearing point of the convergence argument is that "the structural events brought by **commands we sent ourselves** do not re-
        // ignite reconciliation". In headless `pendingSize` is always nil and the resize-pane / refresh-client -C part of `completeEpisode`
        // sends nothing, so this self-excitation path has never been walked in the whole test set:
        // only the GUI walks it. Here we manually have the episode send one resize to fill the gap.
        let survivor = try #require(session.model.visiblePaneID)
        let widthBefore = try #require(session.model.snapshot?.pane(survivor)?.width)

        // A zero-cost hardening left by the T4 review: sampling must be moved to **before** triggering the resize, and cannot wait until
        // the resize poll confirms it landed. The reason: the polling window below is up to 6 seconds long,
        // and if reconciliation happens to jump ahead and complete one extra generation swap during that polling, the old form,
        // sampling `settled` only after the polling ended, would bury that extra swap in the baseline
        // where it cannot be seen: a single extra swap would therefore be let through. Sampling before the resize puts
        // the whole polling window under observation; a real self-excitation loop (swapping generations nonstop) is still caught
        // in the fixed 1.2-second window below, and what is closed here is only the race margin of "a single extra swap landing exactly
        // between the polling and the sampling".
        let settled = session.selectionGeneration
        let controller = session.paneController
        // Since Phase 3 the size is reported at group level (`refresh-client -C`; the pane level does not send it).
        // It still walks the same self-excitation path: change size -> `%layout-change` -> new snapshot -> reconciliation.
        session.paneGroup.reportClientGrid(cols: widthBefore + 20, rows: 30)

        // Arrival assertion (polling): wait for tmux to really change the size, which proves that resize-pane landed,
        // `%layout-change` has been emitted, and the reconciler has re-pulled the snapshot because of **our own command**.
        var resized = false
        for _ in 0..<60 {
            let reported = try harness.cli(
                ["list-panes", "-t", survivor, "-F", "#{pane_width}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if reported != "\(widthBefore)" { resized = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(resized, "the resize did not land, the self-excitation path has still not been walked, the convergence criterion is invalid")

        // Then confirm it has stopped (absence assertion -> fixed observation window).
        try await Task.sleep(for: .milliseconds(1200))
        #expect(session.selectionGeneration == settled,
                "reconciliation excites itself: the episode was swapped \(session.selectionGeneration - settled) more times in 1.2 seconds")
        #expect(session.paneController === controller, "the episode was swapped again after reconciliation")
        await session.shutdown()
    }

    /// `|` is the snapshot's field separator, while a window name is free text that the user (or any external client) can casually write into
    /// `window_name`. The rename is sent through the tmux CLI (iMux's own `renameWindow`
    /// has been deleted and has no callers), and the snapshot is read back through the control protocol.
    /// This goes through real tmux + the control protocol and verifies **end to end**:
    /// 1. the `|` in a window name round-trips as is and does not shift `window_active` / `window_layout`;
    /// 2. the `|` in a pane title is sanitized by the server into `_`, so it cannot shift the VT state bits after it.
    @Test("A | in a name or pane title does not break snapshot parsing")
    func pipeInNamesDoesNotCorruptSnapshot() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "80", "-y", "24"])
        try harness.cli(["select-pane", "-t", "%0", "-T", "ti|tle"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        try harness.cli(["rename-window", "-t", "@0", "build|test"])

        // Arrival assertion (polling): an external rename reaches the snapshot only via `%window-renamed` -> reconciliation.
        var renamed: TmuxWindowInfo?
        for _ in 0..<60 where renamed == nil {
            try await Task.sleep(for: .milliseconds(100))
            renamed = session.model.tabs(in: sid).first { $0.name == "build|test" }
        }
        let window = try #require(renamed, "the name did not round-trip as is: \(session.model.tabs(in: sid).map(\.name))")
        #expect(window.isActive, "window_active was shifted by the | in the name")
        #expect(window.layout.contains("x"), "window_layout was shifted, got [\(window.layout)]")

        let pane = try #require(session.model.activePane(inWindow: window.windowID))
        // The **cost** of server-side sanitizing, pinned here: a `|` in the title becomes `_`.
        // What it buys is the assertion below: the three free-text fields can never shift the VT state bits.
        #expect(pane.title == "ti_tle", "the title was not sanitized by the server, got [\(pane.title)]")
        // If shifted by one cell this would become 0...0: PaneStateRestorer would then synthesize a wrong DECSTBM from it.
        #expect(pane.scrollRegion == 0...(pane.height - 1),
                "the scroll region was shifted, got \(pane.scrollRegion), pane height \(pane.height)")
        await session.shutdown()
    }

    // MARK: - Single source of truth for selection

    /// The selection is a **(session, window) pair**, and writing only half of it splits it.
    ///
    /// Reproduction path (a hard constraint left by T2): during rapid consecutive switches, a late-resuming `select(sessionID:)` is kept out by the
    /// epoch guard and exits in place, but the `selectedSessionID` it had already written synchronously **before**
    /// suspending was not rolled back with it. After that **any** `apply()` of the reconciler
    /// would validate `selectedWindowID` against this stale session, find "this window is not in
    /// this session", and per the fallback rule quietly move the selection to the stale session's active
    /// window: the sidebar highlights B while the terminal shows A, and it happens by itself without the user doing anything.
    @Test("A stale session switch does not split the selection in two")
    func staleSessionSelectDoesNotSplitTheSelection() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "alpha", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-a", "-t", "alpha:{end}"])
        try harness.cli(["new-session", "-d", "-s", "beta", "-x", "80", "-y", "24"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        let sink = RecordingSink()
        session.bind(sink: sink)
        try await session.start()
        let alpha = try #require(session.model.sessions.first { $0.name == "alpha" })
        let beta = try #require(session.model.sessions.first { $0.name == "beta" })
        let alphaTabs = session.model.tabs(in: alpha.sessionID)
        try #require(alphaTabs.count == 2)

        let stale = Task { @MainActor in try? await session.select(sessionID: beta.sessionID) }
        // Spin until it advances to the first suspension point (selectedSessionID written, waiting on switch-client).
        // Use yield rather than sleep: sleep would let it run the whole select to completion and the criterion would be void.
        for _ in 0..<1000 where session.model.selectedSessionID != beta.sessionID {
            await Task.yield()
        }
        try #require(session.model.selectedSessionID == beta.sessionID)

        // At this moment the user clicks alpha's second tab.
        try await session.select(windowID: alphaTabs[1].windowID)
        _ = await stale.value

        // Any apply() of the reconciler: here we replay the current snapshot directly, equivalent and deterministic.
        session.model.apply(try #require(session.model.snapshot))

        #expect(session.model.selectedWindowID == alphaTabs[1].windowID,
                "apply() moved the selection away: the selection was dragged by the stale session to its active window")
        #expect(session.model.selectedSessionID == alpha.sessionID,
                "the session highlighted in the sidebar and the window the terminal is showing have split apart")
        #expect(session.model.visiblePaneID == session.paneController.paneID,
                "the visible pane computed by the model is not the same as the pane the episode actually renders")

        // The single source of truth does not stop at the model: the **subscription** must also land on the session being viewed.
        // The stale run's `switch-client -t beta` has already been sent and cannot be recalled, and before it exits in place
        // it must bring the client back to alpha; otherwise alpha's panes receive not a single byte of %output
        // and the picture stays on the rebuilt screen, looking "fine" while actually frozen.
        let marker = "ALIVE_\(Int.random(in: 1000...9999))"
        let pane = try #require(session.model.visiblePaneID)
        try harness.cli(["send-keys", "-t", pane, "echo \(marker)", "Enter"])
        var alive = false
        for _ in 0..<50 {
            if sink.text.contains(marker) { alive = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(alive, "no live output within 5 seconds: the control client is still on the stale session")
        await session.shutdown()
    }

    /// When viewing a window across sessions the control client must follow.
    ///
    /// tmux's control client is pushed `%output` only for the session it is attached to.
    /// With the client left on the old session, the screen rebuilt by capture still displays and then never moves again:
    /// an "alive but frozen" terminal, harder to notice than an all-black one. A cross-session `select(windowID:)`
    /// is not a hypothetical path: the stale race above, and the reconciliation fallback after an external kill of an entire session,
    /// both reach it.
    @Test("After switching session, live output still gets in")
    func crossSessionSelectKeepsLiveOutputFlowing() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "alpha", "-x", "80", "-y", "24"])
        try harness.cli(["new-session", "-d", "-s", "beta", "-x", "80", "-y", "24"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let alpha = try #require(session.model.sessions.first { $0.name == "alpha" })
        let beta = try #require(session.model.sessions.first { $0.name == "beta" })
        try await session.select(sessionID: alpha.sessionID)

        let betaWindow = try #require(session.model.tabs(in: beta.sessionID).first)
        let betaPane = try #require(session.model.activePane(inWindow: betaWindow.windowID))
        let sink = RecordingSink()
        session.bind(sink: sink)
        try await session.select(windowID: betaWindow.windowID)   // only a window is given, not via select(sessionID:)
        #expect(session.model.selectedSessionID == beta.sessionID,
                "viewing beta's window, yet the sidebar still highlights alpha")

        let marker = "CROSS_\(Int.random(in: 1000...9999))"
        try harness.cli(["send-keys", "-t", betaPane.paneID, "echo \(marker)", "Enter"])
        var seen = false
        for _ in 0..<50 {
            if sink.text.contains(marker) { seen = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(seen, "no new output reached the renderer within 5 seconds: the control client is still on the previous session")
        await session.shutdown()
    }
}
