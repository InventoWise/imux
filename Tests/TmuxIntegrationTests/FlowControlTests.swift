import Testing
import Foundation
@testable import TmuxCore
@testable import TmuxRender

/// Gate 3: flow control under high output — subscription switch, pause resync, still usable after a flood. **Not run by default**, enable on demand:
///
///     MUX_SOAK=1 swift test --filter IntegrationSuite
///
/// Risks guarded: output still flowing in after `FlowController` shuts the stream (`refresh-client -A '%N:off'`);
/// increments getting mixed into the `%pause` resync window (screen flicker); the terminal no longer responding after a flood (about 22 seconds).
/// Why it isn't run by default: production code doesn't use `FlowController` (only the gate probe of IMuxSpikeCLI does);
/// the `-A off` in the production path was removed in Phase 4a (shutting the stream breaks tmux's activity detection, see
/// docs/superpowers/specs/2026-08-15-mux-phase4a-session-ops-design.md §1), and now only `:on` is sent.
/// These two guard code that isn't on the production path, yet take over twenty seconds and are sensitive to machine load.
/// The behavior of the production process under long-running high output is stress-tested by scripts/soak.sh.
extension IntegrationSuite {
  @Suite("Gate 3 flow control",
         .enabled(if: ProcessInfo.processInfo.environment["MUX_SOAK"] != nil))
  @MainActor
  struct FlowControlTests {
    private actor Counter {
        private(set) var value = 0
        func bump() { value += 1 }
        func reset() { value = 0 }
    }

    /// Records increments inside the resync window: `withheld` are the ones correctly blocked, `admitted` are the ones that leaked in.
    /// Both counts together make "atomicity" falsifiable — asserting only admitted==0 is empty,
    /// because it is necessarily 0 when no resync happens.
    private actor ResyncGate {
        private(set) var isResyncing = false
        private(set) var withheld = 0
        private(set) var admitted = 0
        func begin() { isResyncing = true }
        func end() { isResyncing = false }
        func noteWithheld() { withheld += 1 }
        func noteAdmitted() { admitted += 1 }
    }

    /// Cumulative bytes arrived on `%0`. Only used to judge "whether the flood has really stopped" —
    /// both blocked and fed-in ones count; what is asked here is **arrival**, not "whether it was applied".
    private actor ByteMeter {
        private(set) var total = 0
        func add(_ count: Int) { total += count }
    }

    /// Current 1-minute load average. **Only written into failure messages, takes no part in any criterion** —
    /// this test is sensitive to how busy the machine is, and if a failure doesn't carry this number, the next person would have to
    /// redo this whole investigation (this batch has already paid for it twice).
    private static func loadAverage() -> Double {
        var loads = [Double](repeating: 0, count: 3)
        guard getloadavg(&loads, 3) > 0 else { return -1 }
        return loads[0]
    }

    /// Wait until `%0` gets no new bytes within a quiet window = the flood has **really** stopped.
    ///
    /// Why this step must be split out of the marker's budget: `yes flood` is **uncapped**,
    /// and after Ctrl+C tmux still holds a whole backlog, whose size is decided by "how long the flood ran ×
    /// how busy the machine is" — **unbounded**, so no fixed time limit is correct for it. The original 8 seconds
    /// held both "drain the backlog" and "marker round trip", so under high load 8 seconds wasn't enough and
    /// the test went falsely red; and the figure of 8 seconds, by its own failure message, was meant to measure only the latter.
    /// After the split the standard isn't loosened at all (the marker still has only 8 seconds), the load sensitivity is gone,
    /// and it is faster as a bonus — when idle the backlog drains in a few hundred milliseconds.
    ///
    /// Judging "stopped" can only use **absence over a fixed window**: no new bytes for a continuous `quietWindow` means it has stopped.
    /// The very loose outer cap isn't an acceptance criterion, it prevents hanging forever — actually hitting it means Ctrl+C
    /// didn't take effect at all, which is a **real** failure, not slowness.
    private func waitForFloodToStop(_ meter: ByteMeter) async throws -> Bool {
        let quietWindow = Duration.milliseconds(500)
        var last = await meter.total
        for _ in 0..<120 {  // 120 × 500ms = 60s, deliberately very loose
            try await Task.sleep(for: quietWindow)
            let now = await meter.total
            if now == last { return true }
            last = now
        }
        return false
    }

    /// After the stream is shut, an invisible pane should no longer receive its %output.
    @Test func invisiblePaneStopsStreaming() async throws {
        let harness = try TmuxHarness()
        try harness.makeSession()
        defer { harness.kill() }
        try harness.cli(["split-window", "-h", "-t", harness.sessionName])

        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmuxPath, socketName: harness.socketName,
            sessionName: harness.sessionName, rows: 24, cols: 80))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        // // Set up the counting first, then shut the stream: leftover output before and during the shutdown is all counted,
        // // and below the "quiet window" drains them clean rather than betting on a fixed duration.
        let counter = Counter()
        let pump = Task {
            for await message in client.events {
                if case .output(let p, _) = message, p == "%1" { await counter.bump() }
            }
        }
        defer { pump.cancel() }

        let controller = FlowController(client: client)
        try await controller.setVisible(false, pane: "%1")

        // // Wait until the leftovers have really drained. Originally this was a fixed 400ms — **not enough on a busy machine**:
        // // the newly split pane spits out a screen of shell prompt, and those bytes were already on the way
        // // before `-A off` took effect; one arriving late turns the criterion below red (stably reproduced in the full run
        // // after this batch added 23 tests; green 3/3 in isolation). Judging "drained" can only use absence of a
        // // fixed window: no new %1 output for a continuous 500ms means it has stopped.
        // // The outer cap is very loose; it isn't an acceptance criterion, it prevents hanging forever.
        var settled = false
        var last = await counter.value
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(500))
            let now = await counter.value
            if now == last { settled = true; break }
            last = now
        }
        try #require(settled, "leftover output of %1 did not drain within 20 seconds, the stream shutdown itself may not have taken effect")

        // // Only from this moment on is the behavior under test: **newly produced** output after the shutdown must not arrive at all.
        await counter.reset()
        try harness.cli(["send-keys", "-t", "%1", "-H"] +
                        TmuxEscaping.hexBytes("echo hidden-should-not-stream"))
        try harness.cli(["send-keys", "-t", "%1", "Enter"])
        try await Task.sleep(for: .seconds(2))

        let count = await counter.value
        #expect(count == 0, "still received \(count) output(s) of %1 after the stream was shut")
    }

    /// After a flood the terminal must still be usable, and no increments may be mixed in during resync (otherwise it shows as screen flicker).
    @Test func survivesOutputFloodAndStaysResponsive() async throws {
        let harness = try TmuxHarness()
        try harness.makeSession()
        defer { harness.kill() }

        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmuxPath, socketName: harness.socketName,
            sessionName: harness.sessionName, rows: 24, cols: 80))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let loadAtStart = Self.loadAverage()
        let session = PaneTerminalSession(paneID: "%0", cols: 80, rows: 24)
        let gate = ResyncGate()
        let meter = ByteMeter()
        let controller = FlowController(client: client)
        await controller.setResync { pane in
            await gate.begin()
            let snapshot = try await TmuxSnapshot.fetch(using: client)
            if let info = snapshot.pane(pane) {
                try await PaneStateRestorer.restore(pane: info, into: session, using: client)
            }
            // // Deliberately stretch the resync window. In production this window is only a few milliseconds,
            // // and whether an increment happens to fall in is pure luck — that would make the withheld assertion below flaky.
            // // The correctness of the guard has nothing to do with the window length, so the test pins the window,
            // // guaranteeing that under a sustained flood increments necessarily arrive and are necessarily checked.
            try await Task.sleep(for: .milliseconds(800))
            await gate.end()
        }
        try await controller.enable(pauseAfterSeconds: 1)

        let pump = Task {
            for await message in client.events {
                try? await controller.handle(message)
                switch message {
                case .output(let p, let bytes) where p == "%0",
                     .extendedOutput(let p, _, let bytes) where p == "%0":
                    // // Book first and then route: blocked ones also count as "arrived"; whether the flood has stopped has nothing to do with whether increments are applied.
                    await meter.add(bytes.count)
                    // // Block increments while a resync is in progress — this is exactly what "atomic" means.
                    if await gate.isResyncing {
                        await gate.noteWithheld()
                    } else {
                        session.feed(bytes)
                    }
                default:
                    break
                }
            }
        }
        defer { pump.cancel() }

        // // Use an **uncapped** flood: a bounded `head -200000` finishes within a few hundred milliseconds,
        // // and by the time pause is injected there are no increments in the window, so the guard has nothing to check.
        _ = try await client.run(TmuxInput.textCommand("yes flood", pane: "%0"))
        _ = try await client.run(TmuxInput.keyCommand(.enter, pane: "%0"))
        try await Task.sleep(for: .seconds(1))

        // // Inject %pause directly to drive the real recovery path.
        // // Measured: tmux never pauses (the client consumes too fast); if we only waited for it to happen naturally,
        // // this path would never be executed, and the assertions after would be empty.
        //
        // // Inject repeatedly until some window really catches an increment. **Whether a single window is empty is a race result,
        // // not behavior**: whether the window holds increments depends on how many in-flight bytes are still piled in the control connection at that moment;
        // // when the CPU is contended the flood itself produces less and the in-flight buffer instead drains, so the window
        // // is empty — while the guard is entirely correct. Measured: 7 isolated runs, 1 red, and in the red run %0 accumulated
        // // 4.1M bytes, the others 7.9–39.9M, with the blocked count following the byte volume (0 / 1204 / 2888 /
        // // 6054 / 8436 / 8968 / 9785). Stretching the window by 800ms (see setResync) only raised the
        // // win rate and didn't remove the race.
        //
        // // Why giving a few more chances doesn't loosen the standard: when the guard is really broken, `admitted` will be exposed in
        // // **any** non-empty window. So all this assertion needs is "at least one
        // // non-empty window" — it guards against `admitted == 0` being always true (a line of defense added after Phase 0 found the original criterion
        // // unfalsifiable), not "the very first injection must hit".
        // // In the common case the first one succeeds and the loop adds no time; it costs a few extra seconds only when the race is lost.
        var pauseInjections = 0
        while await gate.withheld == 0, pauseInjections < 4 {
            pauseInjections += 1
            try await controller.handle(.pause(pane: "%0"))
            try await Task.sleep(for: .milliseconds(1500))
        }
        // // Stop the flood so the later marker is visible
        _ = try? await client.run(TmuxInput.keyCommand(.control("c"), pane: "%0"))
        // // Wait until the backlog has really drained — the reason is in `waitForFloodToStop`. This step isn't an acceptance criterion,
        // // it just turns the words "after the flood" into a **decidable** moment.
        let floodStopped = try await waitForFloodToStop(meter)
        try #require(floodStopped, """
            60 seconds after Ctrl+C %0 is still emitting bytes — the flood never stopped, \
            so "does it still respond after the flood" can't be answered (starting load \(loadAtStart))
            """)

        let resyncs = await controller.resyncCount
        let withheld = await gate.withheld
        let admitted = await gate.admitted
        let maxAge = await controller.maxObservedAge
        let bytes = await meter.total
        print("[Gate 3] injected pause \(pauseInjections) times, resynced \(resyncs) times,"
              + "blocked \(withheld) / leaked \(admitted) inside windows,"
              + "max lag \(maxAge) ms, %0 accumulated \(bytes) bytes, starting load \(loadAtStart)")

        // // All three assertions are indispensable:
        // // 1) the recovery path really executed — without this, the two below are empty
        #expect(resyncs > 0, "resync never executed, the atomicity assertion is meaningless")
        // // 2) increments really arrived inside the window — proves the window wasn't empty and the guard really did something
        #expect(withheld > 0, """
            Injected pause \(pauseInjections) times; every resync window was empty — the guard was never exercised, \
            so the admitted == 0 check below is vacuously true. %0 accumulated \(bytes) bytes, starting load \(loadAtStart): \
            a low byte count means the flood was starved of CPU, not that the guard is broken
            """)
        // // 3) and none leaked in
        #expect(admitted == 0, "\(admitted) increment(s) leaked in during resync, which would show as screen flicker")

        // // After a flood the terminal must return to a usable state.
        // // These 8 seconds now hold only one thing — the round trip of a new command, exactly what the failure message promises.
        // // The backlog drain was already waited for above, so the **tolerance isn't loosened at all** (8 seconds is still 8 seconds),
        // // but it no longer scales with how busy the machine is. Don't raise this number: the tolerance is itself the acceptance criterion.
        let marker = "AFTER_FLOOD_\(Int.random(in: 1000...9999))"
        _ = try await client.run(TmuxInput.textCommand("echo \(marker)", pane: "%0"))
        _ = try await client.run(TmuxInput.keyCommand(.enter, pane: "%0"))

        var recovered = false
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(100))
            if session.snapshot.plainText.contains(marker) { recovered = true; break }
        }
        #expect(recovered, """
            Terminal did not become responsive after the flood (the flood has stopped, no new marker seen within 8 seconds; \
            starting load \(loadAtStart), current load \(Self.loadAverage()))
            """)
    }
}
}
