import Testing
@testable import IMuxUI

@Suite("CommandPipeline")
@MainActor
struct CommandPipelineTests {
    @Test("strict FIFO: the order the runner receives = the order of enqueue")
    func fifoOrder() async throws {
        let pipeline = CommandPipeline()
        var received: [String] = []
        pipeline.start { received.append($0) }
        for i in 0..<20 { pipeline.enqueue("cmd-\(i)") }
        await pipeline.drain()
        #expect(received == (0..<20).map { "cmd-\($0)" })
    }

    /// `.timeLimit` is not decoration: swift-testing **applies no implicit time limit**, and this package has no
    /// global timeLimit trait either. This test's own failure mode is "polling hits the cap and fails", it cannot hang;
    /// but the barrier of `drain()` inherently has a "wait forever" failure shape, and if any future regression
    /// really leaves a waiter behind forever, without a time limit the **whole run freezes together** — the signal of
    /// all the other tests is destroyed. Minutes is the finest granularity of the trait.
    @Test("shutdown releases a pending drain, leaving no permanent waiter", .timeLimit(.minutes(1)))
    func shutdownReleasesWaiters() async throws {
        // The criterion is "only shutdown can have released drain", not how fast it was released.
        //
        // It used to assert "from shutdown to seeing the release < 1 second", which measured 1.03–1.52 seconds under full parallel run and went red
        // (5 times on 2026-09-12 and 09-14). Instrumented measurement of one of them: drain was released 21ms after shutdown,
        // but the test's own 10ms sleep only woke after 1030ms — that 1 second measured the test's
        // own wake-up delay, not the release.
        //
        // There are three ways drain can be released: shutdown itself; the runner finishes and the pump dequeues as usual; the timer fires and
        // the pump judges dead and exits. Block the latter two, and "was released" itself shows shutdown did it:
        // - The runner hangs on a task the test holds and will not end on its own before the test ends. This wait **deliberately does not respond to
        //   cancellation**: awaiting `.value` does not propagate cancellation to `blocker`, and `pump?.cancel()` in `shutdown()`
        //   cannot wake it (the old `try? await Task.sleep(...)` form would be woken early, the pump would finish by itself
        //   `completedSeq += 1` → `releaseBarriers()`, and the criterion would be empty). It is only released in `defer`.
        // - The timer is injected as 1 hour, unreachable within the test.
        // The runner used to sleep 5 seconds and the timer defaulted to 10 seconds: under heavy load the polling below, counted in rounds, could
        // drag past 5 seconds, the runner finishes by itself and releases drain, and it stays green even if shutdown did not release it.
        let pipeline = CommandPipeline(commandTimeout: .seconds(3600))
        let blocker = Task.detached { try? await Task.sleep(for: .seconds(3600)) }
        defer { blocker.cancel() }
        var started = false
        pipeline.start { _ in
            started = true
            await blocker.value
        }
        pipeline.enqueue("stuck")
        // Arrival polling, not a fixed sleep: `drain()` must be called only after the pump has **already hung**,
        // otherwise the command may have already finished, the barrier was never hung, and the criterion is empty.
        for _ in 0..<200 where !started { try await Task.sleep(for: .milliseconds(10)) }
        try #require(started, "The pump did not pick up the command — the criterion does not hold, not a problem in the code under test")

        // ⚠️ Here you **must not** write `await drained.value` (the original T1 draft did exactly that).
        // When the barrier is not released `drain()` hangs on `withCheckedContinuation`, and it
        // **does not respond to cancellation** — `.timeLimit` can only record an issue when it fires, it cannot pull on that suspension point.
        // T2 measured the consequence on the same-shaped `drainReleasedAfterStall`: the mutated version with
        // `.timeLimit(.minutes(1))` ran for 17 minutes without exiting, freezing the whole run,
        // and destroying the signal of all other tests. A hang must become an assertion that speaks.
        final class Flag {
            var calling = false
            var released = false
        }
        let flag = Flag()
        let drained = Task { @MainActor in
            flag.calling = true
            await pipeline.drain()
            flag.released = true
        }
        // Wait until drain is really hung on the barrier, again without a fixed sleep: the part of `calling` and `drain()` before it suspends
        // runs to completion in the same MainActor task, and `drain()` has only this one barrier
        // suspension point — seeing "called, did not return" means it is hung.
        for _ in 0..<200 where !flag.calling { try await Task.sleep(for: .milliseconds(10)) }
        try #require(flag.calling && !flag.released,
                     "drain is not hung on the barrier — the criterion does not hold, not a problem in the code under test")

        pipeline.shutdown()
        // Bounded polling merely rewrites "wait forever" into an assertion. The cap is counted in rounds, not wall clock:
        // however heavy the load, each round just wakes later.
        for _ in 0..<200 where !flag.released { try await Task.sleep(for: .milliseconds(10)) }
        drained.cancel()
        #expect(flag.released, "drain is still hung after shutdown — the caller is suspended forever")
    }

    @Test("enqueue after shutdown is a silent no-op, the sequence number does not advance")
    func enqueueAfterShutdownIsNoop() async throws {
        let pipeline = CommandPipeline()
        pipeline.start { _ in }
        pipeline.shutdown()
        pipeline.enqueue("late")
        #expect(pipeline.enqueuedSeq == 0, "enqueue after close must not advance the sequence number, otherwise drain waits forever")
        await pipeline.drain()       // must return immediately
    }

    // MARK: - Timeout = connection failure

    @Test("a single command timing out triggers onStall and the pump stops consuming")
    func timeoutTriggersStallAndStopsPump() async throws {
        let pipeline = CommandPipeline(commandTimeout: .milliseconds(100))
        var stalled: String?
        var ranAfterStall = false
        pipeline.onStall = { stalled = $0 }
        pipeline.start { command in
            if command == "hang" { try? await Task.sleep(for: .seconds(60)) }
            else { ranAfterStall = true }
        }
        pipeline.enqueue("hang")
        pipeline.enqueue("next")
        // Arrival assertion: poll for onStall
        for _ in 0..<50 where stalled == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(stalled == "hang")
        // Absence assertion: next must not be executed within a fixed window
        try await Task.sleep(for: .milliseconds(200))
        #expect(!ranAfterStall, "the pump must not keep consuming after being declared dead — misalignment is worse than a hang")
    }

    /// **Must not** `await pipeline.drain()` directly, and **must not** rely on `.timeLimit` as a backstop.
    ///
    /// This one was hit in measurement this round, not deduced: when the barrier is not released `drain()` hangs on
    /// `withCheckedContinuation`, which **does not respond to cancellation** — `.timeLimit` can only record an
    /// issue when it fires and cannot pull on that suspension point. Mutation measurement: with `shutdown()` in `noteStall` deleted,
    /// the direct-write version with `.timeLimit(.minutes(1))` ran for 17 minutes without exiting, freezing the whole run
    /// (the signal of all other tests destroyed).
    ///
    /// The earlier version only "looked" saved by the time limit because the runner's 60s sleep slept its full length and then
    /// the pump `releaseBarriers()` as usual and released it — the runner released it, not the time limit.
    ///
    /// So the criterion becomes the `selectWithinDeadline` pattern in ReconnectTests: throw drain into
    /// a task and poll with a bound on the main thread, so a "hang" becomes an assertion that speaks.
    @Test("a drain hung after a timeout is released")
    func drainReleasedAfterStall() async throws {
        let pipeline = CommandPipeline(commandTimeout: .milliseconds(100))
        pipeline.onStall = { _ in }
        pipeline.start { _ in try? await Task.sleep(for: .seconds(60)) }
        pipeline.enqueue("hang")

        final class Flag { var released = false }
        let flag = Flag()
        let drained = Task { @MainActor in
            await pipeline.drain()
            flag.released = true
        }
        // Arrival assertion: poll for 1s. The timeout point is 100ms, a 10x margin.
        for _ in 0..<50 where !flag.released {
            try await Task.sleep(for: .milliseconds(20))
        }
        drained.cancel()
        #expect(flag.released,
                "drain is still hung after being declared dead — exactly the original symptom of this debt: the critical path of switching tabs freezes forever")
    }

    /// The abandoned runner must receive cancellation, leaving no orphan.
    ///
    /// When declared dead the pump **abandons the runner and leaves** — it hangs on a tmux round trip, waiting for it would be the same as not fixing.
    /// But "not waiting" is not "not caring": without cancel every declared-dead leaves a still-running task,
    /// and reconnect is a button that can be clicked repeatedly. `client.run` may not respond to cancellation (in that case the corpse is collected by
    /// `client.disconnect()`), so here a runner that responds to cancellation sets up the criterion.
    @Test("after a timeout the abandoned runner receives cancellation")
    func abandonedRunnerIsCancelled() async throws {
        let pipeline = CommandPipeline(commandTimeout: .milliseconds(100))
        var runnerEnded = false
        pipeline.onStall = { _ in }
        pipeline.start { _ in
            try? await Task.sleep(for: .seconds(60))
            runnerEnded = true
        }
        pipeline.enqueue("hang")
        // Arrival assertion: poll for 1s. Without cancellation it would sleep the full 60s, so it certainly would not arrive here.
        for _ in 0..<50 where !runnerEnded {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(runnerEnded, "the runner is still hung after being declared dead — every connection break leaves an orphan task")
    }

    /// The timer must **die together with its own command**.
    ///
    /// If the timer that cannot win is not killed, it is not just an orphan — it **crosses wires**: when cmd-0's timer sleeps the full
    /// commandTimeout and wakes, the verdict slot now holds cmd-5's, so a command that has only run a few milliseconds
    /// is declared dead and the connection is cut on the spot. The GUI sends one command per keystroke, which would mean "the connection
    /// certainly breaks commandTimeout seconds after boot".
    ///
    /// Criterion design: each command takes 10ms and the total is 300ms, comfortably crossing the 100ms timeout point,
    /// while each command is itself 10x below the timeout — a real timeout and crossed wires cannot be confused.
    @Test("timers do not cross wires: an earlier command's timer must not declare a later command dead")
    func timerDoesNotLeakAcrossCommands() async throws {
        let pipeline = CommandPipeline(commandTimeout: .milliseconds(100))
        var stalled = false
        var done = 0
        pipeline.onStall = { _ in stalled = true }
        pipeline.start { _ in
            try? await Task.sleep(for: .milliseconds(10))
            done += 1
        }
        for i in 0..<30 { pipeline.enqueue("cmd-\(i)") }
        await pipeline.drain()
        #expect(!stalled, "No command exceeded 10ms, yet someone was declared dead — an earlier command's timer crossed wires")
        #expect(done == 30, "The pump stopped midway, only finished \(done)/30")
    }

    /// A declared-dead verdict must **belong to the current connection**.
    ///
    /// This guards the new gap the timeout opens in the whole generation protection: while the pump hangs on a race, the outside
    /// (reconnect, the disconnect cleanup of `%exit`) may `shutdown()` this pipeline at any time; without the criterion,
    /// after up to `commandTimeout` the timer would still fire, `onStall` reports to the wiring side,
    /// and the wiring side has by then built a **new connection** — a long-void old pipeline cuts the new connection on the spot.
    /// It is the same class as the whole "old task that wakes up too late" set in `IMuxSession`.
    ///
    /// The runner deliberately uses a non-cancellable detached wait: a cancellable `Task.sleep` would be finished early by the
    /// `pump?.cancel()` of `shutdown()`, and then this is not what is being tested.
    @Test("after an external shutdown stall is no longer reported — that connection has been torn down")
    func stallNotReportedAfterExternalShutdown() async throws {
        let pipeline = CommandPipeline(commandTimeout: .milliseconds(100))
        var stalled = false
        var started = false
        pipeline.onStall = { _ in stalled = true }
        pipeline.start { _ in
            // As soon as the runner is entered, `runRacingTimeout` has already hung the verdict slot and started the timer
            // (those two are written **before** starting the work task, see the comment in CommandPipeline).
            // So this flag flipping = "the race is already running", exactly the premise to wait for below.
            started = true
            await Task.detached { try? await Task.sleep(for: .seconds(5)) }.value
        }
        pipeline.enqueue("hang")
        // Arrival polling, **not** `sleep(30ms)`. A fixed sleep is a timing assumption: "30 milliseconds
        // is enough for the pump to start" — it fails when the machine is busy: `shutdown()` lands before the pump, and when the pump wakes
        // `runner` is already nil, it breaks on the spot, and the timer was never started. Then this test is still
        // green but verifies nothing ("no stall reported" because there was no stall to report).
        // This kind of **silent turn into an empty test** is more dangerous than a false red: a false red gets seen, an empty test does not.
        for _ in 0..<200 where !started { try await Task.sleep(for: .milliseconds(10)) }
        try #require(started, "The pump did not pick up the command within 2 seconds — the criterion does not hold, not a problem in the code under test")
        pipeline.shutdown()
        // Absence assertion: a fixed window more than twice past the timeout point (100ms).
        try await Task.sleep(for: .milliseconds(300))
        #expect(!stalled, "A torn-down connection reported a timeout upward, and the wiring side would cut the freshly built new connection on the spot")
    }
}
