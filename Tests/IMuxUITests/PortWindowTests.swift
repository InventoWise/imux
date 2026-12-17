import Foundation
import PortForensics
import Testing
import TmuxCore
@testable import IMuxUI

@MainActor
struct PortWindowTests {
    /// Records how many times each executable was called, to assert that "polling really keeps querying again and again".
    final class CountingRunner: ProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        func count(_ needle: String) -> Int { lock.withLock { counts[needle] ?? 0 } }
        func run(_ executable: String, _ arguments: [String],
                 timeout: Duration) async -> RunResult {
            // A correction to the brief's original draft: there must be a **real** suspension point here (Task.sleep,
            // not just Task.yield()). The reason: the `run()` body of this type originally had no
            // real await — pure synchronous string handling. `PortForensicsModel.look()`
            // internally does `await inspector.inspect/processTree/startedAt` in turn, and if
            // `run()` never suspends, this whole call chain runs to completion on the MainActor in one go,
            // without handing the thread back to the scheduler midway. `foregroundRefreshShowsSpinner`
            // relies on an external `waitUntil` (polling `m.isLooking` every 5ms) to observe this
            // intermediate state — measured with printing (see task-1-report.md): that `look()`
            // Task, from start to finish, ran completely inside the same 5ms window between two polls of `waitUntil`,
            // and `isLooking` going true and back to false was never once seen from outside,
            // the test failed 100% of the time, not occasionally. Switching to
            // `Task.yield()` was tried — still 100% failure: `yield()` gives up execution only when **some other
            // task is ready**, while the resume of that `waitUntil` hangs on a real 5ms timer that has not yet
            // expired and is not in the "ready" queue, so `yield()` has nobody to yield to. What is really needed is **real
            // time passing**, so the timer gets a chance to expire — so here it becomes a 2ms
            // `Task.sleep`: one `look()` calls `run()` three times (lsof / ps -axo of processTree
            // / ps -o lstart= of startedAt), about 6ms in total, comfortably
            // exceeding the 5ms polling granularity, verified with 5 repeated runs and zero failures. This change only
            // affects the call duration of this fake, and changes neither the return content of any call nor
            // the `count()` counting logic. In this file **11** cases use it (review M-g
            // correction: the previous version said "the other 7", and what `grep -c "CountingRunner()"` gives
            // is 11 — a statement + a concrete number + one grep is enough to check, so it should have been checked before writing),
            // and the 10 other than this one (including `pollingRepeats`/
            // `pollingStops` which fail on a 3-second timeout) use amounts far below their 3-second bound, and are not dragged
            // into the risk range by these few milliseconds.
            try? await Task.sleep(for: .milliseconds(2))
            let key = ([executable] + arguments).joined(separator: " ")
            lock.withLock {
                if key.contains("lsof") { counts["lsof", default: 0] += 1 }
                // Single-port lookups (`-iTCP:<port>`) are counted separately: the port view's full list (`-iTCP` without a port)
                // refreshes every round, and "do not look up a single port when no port is expanded" relies on this count (spec 2026-10-16-imux-port-view-design §3.5).
                if arguments.contains(where: { $0.hasPrefix("-iTCP:") }) { counts["lsof-port", default: 0] += 1 }
                if key.contains("ps -axo") { counts["ps", default: 0] += 1 }
            }
            if key.contains("lsof") {
                return RunResult(stdout: "p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            if key.contains("ps -axo") {
                return RunResult(stdout: "9369 1 \(NSUserName()) node index.js\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
        }
    }

    struct SilentTerminator: ProcessTerminator {
        func terminate(pid: Int32, signal: Int32) -> Bool { true }
    }

    private func model(_ runner: CountingRunner,
                       pollInterval: Duration = .milliseconds(20)) -> PortForensicsModel {
        PortForensicsModel(inspector: PortInspector(runner: runner),
                           terminator: SilentTerminator(),
                           panes: { [:] }, sessionNames: { [:] },
                           pollInterval: pollInterval)
    }

    /// During polling, wait until the condition holds, at most `bound`; a timeout fails rather than hangs.
    /// (Lesson of this repo: a test asserting "something will happen within the time limit" must fail
    /// when the mechanism under test breaks, and must not wait forever — a hung test is far more dangerous than a red one.)
    private func waitUntil(_ bound: Duration = .seconds(3),
                           _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: bound)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    @Test("no single-port polling when no port is expanded — only the full list refreshes")
    func noPollingWithoutReport() async {
        let runner = CountingRunner()
        let m = model(runner)
        m.openPanel(port: nil)
        m.setPollingEnabled(true)
        // Wait until the full list has really refreshed two rounds (wall-clock sleeps go red under load in a full parallel run).
        #expect(await waitUntil { runner.count("lsof") >= 2 }, "the full list should be refreshing while the port view is open")
        #expect(runner.count("lsof-port") == 0)
        m.setPollingEnabled(false)
    }

    @Test("background refresh does not set isLooking — otherwise the spinner flashes every 4 seconds")
    func backgroundRefreshDoesNotFlashSpinner() async {
        let runner = CountingRunner()
        let m = model(runner)
        await m.look(port: 13000, isBackgroundRefresh: true)
        #expect(m.isLooking == false)
        #expect(m.report?.port == 13000)
    }

    @Test("foreground refresh sets isLooking as usual")
    func foregroundRefreshShowsSpinner() async {
        let runner = CountingRunner()
        let m = model(runner)
        let task = Task { await m.look(port: 13000) }
        #expect(await waitUntil { m.isLooking })
        await task.value
        #expect(m.isLooking == false)
    }

    @Test("after a successful look lastUpdated is non-nil, written by both foreground and background")
    func lastUpdatedIsWritten() async {
        let runner = CountingRunner()
        let m = model(runner)
        #expect(m.lastUpdated == nil)
        await m.look(port: 13000)
        let afterForeground = m.lastUpdated
        #expect(afterForeground != nil)
        try? await Task.sleep(for: .milliseconds(10))
        await m.look(port: 13000, isBackgroundRefresh: true)
        #expect(m.lastUpdated != nil)
        #expect(m.lastUpdated != afterForeground, "the background refresh did not update the timestamp")
    }

    /// **After review H1, `true` and `false` are no longer symmetric, and this test's assertions changed accordingly**:
    /// `openPanel` sends `true` every time (even if the panel was already open) — it is a "bring the panel
    /// to the front" command, not a state flip; if the click is swallowed while the panel is minimized / covered,
    /// the user runs into "click once, the thing is gone, no way back" (see the property docs of
    /// `PortForensicsModel.onPanelOpenChanged` and
    /// `PortPanelWhileOpenTests`). The `closePanel` half is **unchanged by a single word**: it still sends `false`
    /// only on a real change, and this half is the defense against an infinite loop (the window layer receives `false` and closes the window,
    /// and closing the window calls back `closePanel()`), so it must not be relaxed along with it.
    @Test("openPanel sends true every time; closePanel sends false only on a real change")
    func panelOpenChangedFires() async {
        let runner = CountingRunner()
        let m = model(runner)
        var events: [Bool] = []
        m.onPanelOpenChanged = { events.append($0) }
        m.openPanel(port: 13000)
        #expect(await waitUntil { m.report?.port == 13000 }, "precondition does not hold")
        m.openPanel(port: 13000)        // already open, the same port still needs a re-sent true (H1)
        // A new conflict hitting exactly the port being watched is a common path (restarting the dev server fails repeatedly),
        // and reopening is only "bring the panel to the front", it must not clear the conclusion already obtained.
        #expect(m.report?.port == 13000, "reopening the same port must not clear the conclusion already obtained")
        m.closePanel()
        m.closePanel()                  // already closed, must not trigger again
        #expect(events == [true, true, false])
    }

    @Test("when a new conflict arrives only the notice bar changes, the port being viewed in the window is untouched")
    func newConflictDoesNotStealTheView() async {
        let runner = CountingRunner()
        let m = model(runner)
        m.openPanel(port: 13000)
        #expect(await waitUntil { m.report?.port == 13000 })
        m.observe(pane: "%1",
                  bytes: Array("listen EADDRINUSE: address already in use 0.0.0.0:3000\n".utf8))
        #expect(m.banner?.port == 3000, "the notice bar should switch to the new port")
        #expect(m.report?.port == 13000, "the window content must not be pulled away by the new conflict")
    }

    /// Records how many `run()` calls have not returned at the same moment — directly catches "whether the probes of two looks
    /// overlap", instead of relying on indirect signals like call counts. Each call sleeps a small real amount of time
    /// (simulating the little time a real probe takes to run), so that overlap (if it really happens) has
    /// a chance to be caught — if all returned instantly, even two truly concurrent calls would most likely go uncaught.
    final class ConcurrencyProbeRunner: ProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var inFlight = 0
        private var maxObserved = 0
        func maxObservedConcurrency() -> Int { lock.withLock { maxObserved } }
        func run(_ executable: String, _ arguments: [String],
                 timeout: Duration) async -> RunResult {
            lock.withLock { inFlight += 1; maxObserved = Swift.max(maxObserved, inFlight) }
            try? await Task.sleep(for: .milliseconds(15))
            let key = ([executable] + arguments).joined(separator: " ")
            lock.withLock { inFlight -= 1 }
            if key.contains("lsof") {
                return RunResult(stdout: "p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            if key.contains("ps -axo") {
                return RunResult(stdout: "9369 1 \(NSUserName()) node index.js\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
        }
    }

    /// Pins a real gap found in measurement during review (not among the brief's original 8 cases):
    /// `openPanel` switching port and the background polling each start their own Task, unaware of each other; if the user,
    /// while polling is still in flight, clicks "View" on the notice bar to switch ports, two sets of probes really are in flight at once —
    /// measured with a fake runner that records "how many run() have not returned at the same moment",
    /// `maxObservedConcurrency` did reach 2. This is exactly the shape the `ProcessRunner` cooperative
    /// thread pool starvation accounting fears most (details in the docs of `scheduleLook`), so
    /// a regression test is pinned here, rather than only confirming it verbally in a report.
    @Test("when switching port while background polling is in flight, the probes of the two looks must not overlap")
    func reopeningDuringActivePollingDoesNotOverlapProbes() async {
        let runner = ConcurrencyProbeRunner()
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: SilentTerminator(),
                                   panes: { [:] }, sessionNames: { [:] },
                                   pollInterval: .milliseconds(5))
        m.openPanel(port: 13000)
        #expect(await waitUntil { m.report != nil })
        m.setPollingEnabled(true)
        // Let the polling loop really run and get into the middle of the 15ms sleep inside some look,
        // so that the openPanel below most likely hits a window where "a background look is in flight".
        try? await Task.sleep(for: .milliseconds(8))
        m.openPanel(port: 13001)
        try? await Task.sleep(for: .milliseconds(200))
        m.setPollingEnabled(false)
        #expect(runner.maxObservedConcurrency() <= 1,
                "the probes of the two looks overlapped, max concurrency \(runner.maxObservedConcurrency())")
    }

    // MARK: - C1: requestLook must be the queuing entry that cannot be bypassed

    /// A real gap caught by re-review C1: `look(port:isBackgroundRefresh:)` used to be
    /// `public`, and the manual "Look up" button of `PortInspectorView` then called
    /// `Task { await model.look(port: p) }` directly, completely bypassing the queuing of `scheduleLook`.
    /// The review wrote its own probe and measured: clicking manual lookup 5 times in a row, `maxObservedConcurrency`
    /// rushed to 5, hitting `/usr/sbin/lsof`. Now the only public entry is
    /// `requestLook(port:)`, which forwards to `scheduleLook` — this test pins the concrete shape of
    /// "clicking manual lookup repeatedly".
    @Test("clicking requestLook repeatedly does not make probes overlap")
    func rapidRequestLookDoesNotOverlapProbes() async {
        let runner = ConcurrencyProbeRunner()
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: SilentTerminator(),
                                   panes: { [:] }, sessionNames: { [:] })
        for port in [13000, 13001, 13002, 13003, 13004] {
            m.requestLook(port: port)
        }
        try? await Task.sleep(for: .milliseconds(300))
        #expect(runner.maxObservedConcurrency() <= 1,
                "clicking requestLook repeatedly made the probes overlap, max concurrency \(runner.maxObservedConcurrency())")
    }

    /// The second probe shape of re-review C1: "clicking manual lookup repeatedly + polling both on" — the review measured
    /// `maxObservedConcurrency` also rushing to 5, hitting `/bin/ps`. Together with the previous one it
    /// covers the two shapes PROBE-B / PROBE-B2 given by the review.
    @Test("requestLook and background polling at the same time, the probes still do not overlap")
    func requestLookDuringActivePollingDoesNotOverlapProbes() async {
        let runner = ConcurrencyProbeRunner()
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: SilentTerminator(),
                                   panes: { [:] }, sessionNames: { [:] },
                                   pollInterval: .milliseconds(5))
        m.openPanel(port: 13000)
        #expect(await waitUntil { m.report != nil })
        m.setPollingEnabled(true)
        for port in [13001, 13002, 13003, 13004, 13005] {
            try? await Task.sleep(for: .milliseconds(3))
            m.requestLook(port: port)
        }
        try? await Task.sleep(for: .milliseconds(300))
        m.setPollingEnabled(false)
        #expect(runner.maxObservedConcurrency() <= 1,
                "the probes overlapped when requestLook and polling ran at the same time, max concurrency \(runner.maxObservedConcurrency())")
    }

    // MARK: - I4: the spinner must light up during the queued wait too

    /// Re-review I4: `scheduleLook` first does `await previous?.value` before it is the turn of
    /// `look()` itself to set `isLooking` — if `isLooking` were set only inside `look()`,
    /// the window while queued waiting for the previous look to finish would not light the spinner, and after the user
    /// clicked "View" to switch ports, the UI would sit silent for a while (a single probe has a 2-second timeout, one
    /// look has at most three or four probes, a few seconds in the worst case) still showing the old port's conclusion, looking like
    /// nothing happened.
    ///
    /// **Review D2 record, the results of two successive attempts this round**: the previous version of this test only did
    /// one synchronous snapshot assertion after `openPanel`, and the description said "while queued waiting",
    /// but the snapshot and `scheduleLook` cross no suspension point, so it could not prove "the whole
    /// wait", only "already set at the moment of initiation" — the description claimed more than the code proved.
    /// A runner that really sleeps 15ms + `currentInFlight()` to confirm that the background look
    /// is in flight, then polling until the foreground look completes, was tried and is stronger in theory, but this approach
    /// **depends on two asynchronous operations, each based on a real `Task.sleep`, colliding in relative timing**
    /// — not a monotonic wait of the "will eventually be true" kind, but "two independent wall-clock timelines
    /// need to overlap". This machine is not a clean CI environment (`uptime` shows 9 users
    /// logged in at once, `ps` shows another concurrently running Claude Code session and several
    /// heavyweight GUI processes), and when running the full suite at full load this approach was measured failing twice in a row
    /// (once stuck at "could not collide with the background look in flight", once at "the foreground look could not
    /// finish before the timeout", and relaxing the bound from 1 second to 10 seconds did not stabilize it) — and both failures
    /// happened when **other existing cases in the same batch, completely unrelated to this change**, also timed out at the
    /// same moment, which shows it was environment noise, not a logic error; but a test that environment noise
    /// can fail is still a bad test, the other side of the same discipline as "a hung test is more dangerous
    /// than a red one".
    ///
    /// Fall back to an assertion that proves only "already set at the moment of initiation", which **definitely holds and depends on no wall-clock
    /// time**: between the two `openPanel` calls there is no `await`, both are purely synchronous
    /// code paths (the `isLooking = true` of `scheduleLook` runs before the Task is created),
    /// so whether `isLooking` is already `true` before the second call depends only on
    /// whether the first call reached that line of code, and has nothing to do with how busy the machine is or how slow Task scheduling is
    /// — it is one of the few tests in this file that contain no `Task.sleep`/`waitUntil`,
    /// and it tests exactly this determinism. The description is narrowed to the range actually proven.
    @Test("scheduleLook sets isLooking synchronously before waiting for the previous look")
    func schedulingSynchronouslySetsIsLookingBeforeWaitingOnPrevious() async {
        let runner = CountingRunner()
        let m = model(runner)
        m.openPanel(port: 13000)
        // Immediately open again with a different port — no suspension point is crossed between this line and the previous one,
        // at this moment `lookTask` is the Task created by the previous call, most likely not finished yet
        // (whether it has finished does not affect this assertion).
        m.openPanel(port: 13001)
        #expect(m.isLooking == true,
                "scheduleLook should set isLooking synchronously at the moment of queuing, before waiting for the previous look")
    }

    // MARK: - I1: a background refresh must not indiscriminately wipe the force-kill recheck entry

    /// Re-review I1: `look()` used to clear `forceKillRecheck` at the start regardless of
    /// foreground / background, while polling calls a background look every `pollInterval`
    /// (4 seconds in production). Under production parameters `forceKillRecheckDelay=3s`, `pollInterval=4s`:
    /// after SIGTERM is sent the force-kill button has just appeared at t≈3s, and the next background poll at t≈4s
    /// wiped it — SIGTERM → SIGKILL is the main operation of this feature, interrupted by its own
    /// polling. This test pins the half "when the pid is still in the result, the background refresh does not clear".
    @Test("background refresh does not clear the force-kill recheck entry — as long as that pid is still in the new result")
    func backgroundRefreshPreservesForceKillRecheckWhilePidStillPresent() async {
        let runner = CountingRunner()
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: SilentTerminator(),
                                   panes: { [:] }, sessionNames: { [:] },
                                   forceKillRecheckDelay: .milliseconds(10),
                                   pollInterval: .milliseconds(20))
        m.openPanel(port: 13000)
        // **No force unwrap**: `waitUntil` may really time out when running the full suite at full load —
        // force unwrapping would escalate a timeout from "this test fails" to "the whole test process crashes,
        // and the results of all the other tests are lost together", far more dangerous than a single red test (the same discipline
        // is in the docs of `waitUntil` itself). If the premise does not hold, record a failure and exit gracefully.
        let reportReady = await waitUntil { m.report != nil }
        guard reportReady, let entry = m.report?.entries.first else {
            Issue.record("could not get a report before the timeout after openPanel, the test premise does not hold")
            return
        }
        _ = await m.terminate(entry, force: false)
        #expect(await waitUntil { m.forceKillRecheck?.pid == entry.listener.pid })
        #expect(m.forceKillRecheck?.outcome == .stillRunning)
        // In the fixed lsof output of CountingRunner pid 9369 is still listening — the background refresh
        // must not clear the force-kill entry just obtained.
        await m.look(port: 13000, isBackgroundRefresh: true)
        #expect(m.forceKillRecheck?.pid == entry.listener.pid,
                "the background refresh cleared the force-kill recheck entry, even though that pid is still in the result")
    }

    /// `lsof` returns pid 9369 listening the first time and empty afterwards — simulating "the background refresh
    /// finds the process has exited and nobody listens on the port". `ps -axo` keeps `CountingRunner`'s
    /// fixed values, enough for `terminate()` to finish the identity recheck (`checkIdentity` only needs
    /// the pid to be found in the process tree).
    final class PidVanishingRunner: ProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var lsofCallCount = 0
        func run(_ executable: String, _ arguments: [String],
                 timeout: Duration) async -> RunResult {
            try? await Task.sleep(for: .milliseconds(2))
            let key = ([executable] + arguments).joined(separator: " ")
            if key.contains("lsof") {
                let isFirstCall = lock.withLock {
                    lsofCallCount += 1
                    return lsofCallCount == 1
                }
                if isFirstCall {
                    return RunResult(stdout: "p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n",
                                     stderr: "", exitCode: 0, timedOut: false)
                }
                return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
            }
            if key.contains("ps -axo") {
                return RunResult(stdout: "9369 1 \(NSUserName()) node index.js\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
        }
    }

    /// The other half of re-review I1: "the pid is really gone, so clear" — a precise clearing criterion, not
    /// "never clear". From the second call on `PidVanishingRunner` returns empty-handed for both lsof/netstat,
    /// landing on `.free` (definitely nobody listening) — after **review N1** this is the
    /// only one of the three outcome branches that is "knowledge, should clear", and here `outcome == .free` is asserted explicitly, pinning this
    /// premise down instead of leaving it an implicit assumption.
    @Test("the background refresh's new result is .free (definitely nobody listening) — clears the force-kill recheck entry")
    func backgroundRefreshClearsForceKillRecheckWhenOutcomeIsFree() async {
        let runner = PidVanishingRunner()
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: SilentTerminator(),
                                   panes: { [:] }, sessionNames: { [:] },
                                   forceKillRecheckDelay: .milliseconds(10),
                                   pollInterval: .milliseconds(20))
        m.openPanel(port: 13000)
        // No force unwrap, for the same reason as the previous test.
        let reportReady = await waitUntil { m.report != nil }
        guard reportReady, let entry = m.report?.entries.first else {
            Issue.record("could not get a report before the timeout after openPanel, the test premise does not hold")
            return
        }
        _ = await m.terminate(entry, force: false)
        #expect(await waitUntil { m.forceKillRecheck?.pid == entry.listener.pid })
        // The next background refresh finds both lsof/netstat empty-handed (the process really exited, nobody
        // listens on the port) — that pid disappeared from the new result, and the force-kill entry pointing at it
        // should be cleared.
        await m.look(port: 13000, isBackgroundRefresh: true)
        #expect(m.report?.outcome == .free, "test premise does not hold: this runner should produce .free")
        #expect(m.forceKillRecheck == nil,
                "when the new result is .free, the force-kill entry should be cleared")
    }

    /// lsof returns pid 9369 listening the first time, and a **different pid** (9999) listening the second time
    /// — this is the signature scenario of this feature: restart the dev server, and the port is taken over by a new process.
    /// `ps -axo` fixedly lists both pids, enough for the identity recheck of `terminate()`
    /// (which uses the first pid) and the background refresh (which uses the second) each to find
    /// the row it needs.
    final class PidReplacedRunner: ProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var lsofCallCount = 0
        func run(_ executable: String, _ arguments: [String],
                 timeout: Duration) async -> RunResult {
            try? await Task.sleep(for: .milliseconds(2))
            let key = ([executable] + arguments).joined(separator: " ")
            if key.contains("lsof") {
                let isFirstCall = lock.withLock {
                    lsofCallCount += 1
                    return lsofCallCount == 1
                }
                if isFirstCall {
                    return RunResult(stdout: "p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n",
                                     stderr: "", exitCode: 0, timedOut: false)
                }
                // The port has been taken over by a new process — the old pid 9369 no longer listens, and the new pid 9999 takes its place.
                return RunResult(stdout: "p9999\nR1\ncnode\nL\(NSUserName())\nn*:13000\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            if key.contains("ps -axo") {
                return RunResult(stdout: "9369 1 \(NSUserName()) node index.js\n"
                                 + "9999 1 \(NSUserName()) node index.js\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
        }
    }

    /// A coverage hole found in re-review (not a defect — the behavior was measured to be right, it is just that after the criterion was split
    /// the "should clear" direction of the `.listeners` branch lost its dedicated coverage, which the `.free`
    /// test covered in passing with "not found in the pid array", but no test specifically covered the signature scenario "the new result
    /// is itself `.listeners`, just that specific pid is not in it").
    @Test(".listeners with the port taken over by another pid — clears the force-kill recheck entry")
    func backgroundRefreshClearsForceKillRecheckWhenPortTakenOverByDifferentPid() async {
        let runner = PidReplacedRunner()
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: SilentTerminator(),
                                   panes: { [:] }, sessionNames: { [:] },
                                   forceKillRecheckDelay: .milliseconds(10),
                                   pollInterval: .milliseconds(20))
        m.openPanel(port: 13000)
        let reportReady = await waitUntil { m.report != nil }
        guard reportReady, let entry = m.report?.entries.first else {
            Issue.record("could not get a report before the timeout after openPanel, the test premise does not hold")
            return
        }
        _ = await m.terminate(entry, force: false)
        #expect(await waitUntil { m.forceKillRecheck?.pid == entry.listener.pid })
        // The next background refresh finds the port taken over by a new process (pid 9999) — restart dev server
        // → port taken over by a new process → the force-kill entry pointing at the old pid should disappear.
        await m.look(port: 13000, isBackgroundRefresh: true)
        guard case .listeners(let listeners) = m.report?.outcome else {
            Issue.record("test premise does not hold: this runner should produce .listeners")
            return
        }
        #expect(listeners.map(\.pid) == [9999],
                "test premise does not hold: the port should already be taken over by pid 9999")
        #expect(m.forceKillRecheck == nil,
                "the port has been taken over by another pid, the force-kill entry should be cleared")
    }

    /// lsof returns pid 9369 listening the first time, then **times out** — simulating "when the background refresh happens the machine is
    /// busy and the probe itself did not get it". `ps -axo` keeps the fixed values, enough to complete the identity recheck of
    /// `terminate()`.
    final class ProbeTimesOutAfterFirstCallRunner: ProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var lsofCallCount = 0
        func run(_ executable: String, _ arguments: [String],
                 timeout: Duration) async -> RunResult {
            try? await Task.sleep(for: .milliseconds(2))
            let key = ([executable] + arguments).joined(separator: " ")
            if key.contains("lsof") {
                let isFirstCall = lock.withLock {
                    lsofCallCount += 1
                    return lsofCallCount == 1
                }
                if isFirstCall {
                    return RunResult(stdout: "p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n",
                                     stderr: "", exitCode: 0, timedOut: false)
                }
                // All later calls time out — when the machine is busy, the probe itself did not get it.
                return RunResult(stdout: "", stderr: "", exitCode: -1, timedOut: true)
            }
            if key.contains("ps -axo") {
                return RunResult(stdout: "9369 1 \(NSUserName()) node index.js\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
        }
    }

    /// Re-review N1: a probe that did not get it (`.probeUnavailable`) must not be taken as "the pid is
    /// gone" — that is "don't know", not "knowledge". The original criterion only looked at the new result's
    /// `entries` array, the early-return branch unconditionally passed `[]` in, `.probeUnavailable` fell
    /// into this branch, the pid naturally could not be found in an empty array, and so it was misjudged as "gone".
    @Test("on .probeUnavailable (the probe did not get it) the force-kill recheck entry is not cleared")
    func backgroundRefreshPreservesForceKillRecheckWhenProbeUnavailable() async {
        let runner = ProbeTimesOutAfterFirstCallRunner()
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: SilentTerminator(),
                                   panes: { [:] }, sessionNames: { [:] },
                                   forceKillRecheckDelay: .milliseconds(10),
                                   pollInterval: .milliseconds(20))
        m.openPanel(port: 13000)
        let reportReady = await waitUntil { m.report != nil }
        guard reportReady, let entry = m.report?.entries.first else {
            Issue.record("could not get a report before the timeout after openPanel, the test premise does not hold")
            return
        }
        _ = await m.terminate(entry, force: false)
        #expect(await waitUntil { m.forceKillRecheck?.pid == entry.listener.pid })
        // The next background refresh meets an lsof timeout — the probe itself did not get it, it is not known whether this pid
        // is still there, and the force-kill entry must not be cleared.
        await m.look(port: 13000, isBackgroundRefresh: true)
        #expect(m.forceKillRecheck?.pid == entry.listener.pid,
                "when the probe did not get it the force-kill recheck entry must not be cleared — that is 'don't know', not 'gone'")
        // **The observation point of the premise assertion changed because of review H2**: a background refresh meeting an "unknown" outcome
        // no longer overwrites `report`, so this round's outcome can no longer be read from `report`. Changed to
        // looking up again in the foreground to observe — after the 2nd call this runner's lsof behaves identically
        // (always times out), so what this foreground look sees is what that background refresh just saw.
        // The main assertion is already done above, and this foreground look clearing `forceKillRecheck` in passing
        // does not affect it.
        #expect(m.lastProbeFailure == "lsof timed out", "the background refresh should record that this round did not get it")
        await m.look(port: 13000)
        guard case .probeUnavailable = m.report?.outcome else {
            Issue.record("test premise does not hold: this runner should produce .probeUnavailable")
            return
        }
    }

    /// lsof returns pid 9369 listening the first time; afterwards lsof comes back empty-handed, but netstat
    /// **clearly sees** port 13000 still held by pid 9369 — simulating "lsof cannot see the details
    /// because of permissions, but that process is plainly still running" (`.invisible`).
    final class ProbeGoesInvisibleAfterFirstCallRunner: ProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var lsofCallCount = 0
        func run(_ executable: String, _ arguments: [String],
                 timeout: Duration) async -> RunResult {
            try? await Task.sleep(for: .milliseconds(2))
            let key = ([executable] + arguments).joined(separator: " ")
            if key.contains("lsof") {
                let isFirstCall = lock.withLock {
                    lsofCallCount += 1
                    return lsofCallCount == 1
                }
                if isFirstCall {
                    return RunResult(stdout: "p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n",
                                     stderr: "", exitCode: 0, timedOut: false)
                }
                return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
            }
            if key.contains("netstat") {
                // The format is taken from the sample row already verified in PortForensicsTests/InspectorTests.swift,
                // changed to port 13000, pid 9369, consistent with what the previous lsof gave.
                let line = """
                tcp4       0      0  *.13000                   *.*                    LISTEN \
                0            0  131072  131072              node:9369    00100 00000106 \
                0000000002623996 00000001 00000800      1      0 000000
                """
                return RunResult(stdout: line, stderr: "", exitCode: 0, timedOut: false)
            }
            if key.contains("ps -axo") {
                return RunResult(stdout: "9369 1 \(NSUserName()) node index.js\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
        }
    }

    /// Re-review N1: `.invisible` means netstat **clearly sees** the port still held by someone, only that
    /// lsof cannot see the details because of permissions — that is not "gone", it is "cannot see clearly", and the force-kill should not be cleared
    /// (the force-kill recheck entry).
    @Test(".invisible (netstat clearly sees it is still there, lsof cannot see the details): the force-kill recheck entry is not cleared")
    func backgroundRefreshPreservesForceKillRecheckWhenInvisible() async {
        let runner = ProbeGoesInvisibleAfterFirstCallRunner()
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: SilentTerminator(),
                                   panes: { [:] }, sessionNames: { [:] },
                                   forceKillRecheckDelay: .milliseconds(10),
                                   pollInterval: .milliseconds(20))
        m.openPanel(port: 13000)
        let reportReady = await waitUntil { m.report != nil }
        guard reportReady, let entry = m.report?.entries.first else {
            Issue.record("could not get a report before the timeout after openPanel, the test premise does not hold")
            return
        }
        _ = await m.terminate(entry, force: false)
        #expect(await waitUntil { m.forceKillRecheck?.pid == entry.listener.pid })
        await m.look(port: 13000, isBackgroundRefresh: true)
        #expect(m.forceKillRecheck?.pid == entry.listener.pid,
                "netstat clearly sees that pid is still there, the force-kill recheck entry must not be cleared")
        // The observation point of the premise assertion changed because of review H2, for the same reason as
        // `backgroundRefreshPreservesForceKillRecheckWhenProbeUnavailable`：
        // `.invisible` is also on the "don't know" side, and a background refresh no longer overwrites `report`.
        #expect(m.lastProbeFailure != nil, "the background refresh should record that this round gave no conclusion")
        await m.look(port: 13000)
        #expect(m.report?.outcome == .invisible(pids: [9369]),
                "test premise does not hold: this runner should produce .invisible(pids: [9369])")
    }

    // MARK: - I3: polling must not go out permanently when report was once nil

    /// Re-review I3: the original polling loop body did a plain `return` when `report == nil`, making
    /// the whole loop exit early. Turning polling on in the manual input box state (`openPanel(port: nil)`)
    /// is a real path (the window layer of Task 3 calls
    /// `setPollingEnabled(true)` when the window is visible), and after the user manually looks up a result, `report` goes from
    /// `nil` to a value, but the loop was long dead, and from then on the UI no longer refreshes automatically, with no
    /// notice. What is verified here: after polling has run several rounds with `report` still `nil`, a manual lookup gets
    /// a result, and polling can still keep refreshing automatically.
    @Test("after a manual input lookup gets a result, polling does not go out permanently just because report was nil at first")
    func pollingRecoversAfterInitiallyNilReport() async {
        let runner = CountingRunner()
        let m = model(runner)
        m.openPanel(port: nil)
        m.setPollingEnabled(true)
        // The polling loop runs several rounds with report nil all along — it must not really look anything up, nor
        // exit the loop early.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(runner.count("lsof-port") == 0, "no single-port lookup when report is nil")
        // The user later manually gets a result.
        await m.look(port: 13000)
        #expect(await waitUntil { m.report != nil })
        // If the polling loop had already returned and died during the time report was once nil, here
        // it would never refresh automatically again; use waitUntil to assert it is still alive and still looking up.
        let before = runner.count("lsof-port")
        #expect(await waitUntil { runner.count("lsof-port") > before },
                "polling went out permanently when report was once nil, and after a manual lookup got a result it no longer refreshes automatically")
        m.setPollingEnabled(false)
    }

    // MARK: - Task 3 review C1: reopening on a different port must not show the leftover old port

    /// lsof's responses are distinguished by the port asked — the port number itself is encoded into the fake pid
    /// (`p13000`/`p14000`), making it easy to assert which port `report.port` really lands on,
    /// rather than only counting how many calls were made. `ps -axo` fixedly lists the pid of each of the two ports, enough for each side's
    /// probe to find its own process tree.
    final class PortEchoingRunner: ProcessRunner, @unchecked Sendable {
        func run(_ executable: String, _ arguments: [String],
                 timeout: Duration) async -> RunResult {
            try? await Task.sleep(for: .milliseconds(2))
            let key = ([executable] + arguments).joined(separator: " ")
            if key.contains("lsof"),
               let portArg = arguments.first(where: { $0.hasPrefix("-iTCP:") }),
               let port = Int(portArg.dropFirst("-iTCP:".count)) {
                return RunResult(stdout: "p\(port)\nR1\ncnode\nL\(NSUserName())\nn*:\(port)\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            if key.contains("ps -axo") {
                return RunResult(
                    stdout: "13000 1 \(NSUserName()) node a.js\n14000 1 \(NSUserName()) node b.js\n",
                    stderr: "", exitCode: 0, timedOut: false)
            }
            return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
        }
    }

    /// A real defect confirmed by measurement in review C1: `openPanel(port:)` used to do `setPanelOpen(true)` first
    /// and then `scheduleLook(new port)`. `setPanelOpen(true)` synchronously triggers
    /// `onPanelOpenChanged(true)` — in the production wiring this is `PortPanelPresence`, which synchronously calls
    /// `setPollingEnabled(true)`. The polling Task created in this step, the first time
    /// its loop reads `self.report?.port`, finds `report` still the old value left by **the previous port**
    /// (not cleared yet), so it queued another background look for the old port; and the `lookTask?.cancel()` at the start of `scheduleLook`
    /// then cancelled the foreground look for the new port that this method would start next,
    /// and the new port's result was dropped directly by `guard !Task.isCancelled` in `look()` — in the end
    /// `report` stayed on the old port, and this result is what is used to kill processes.
    ///
    /// **This test must replicate the wiring where `onPanelOpenChanged` synchronously triggers `setPollingEnabled`**:
    /// calling the two model APIs `openPanel`/`setPollingEnabled` directly, with neither
    /// triggering the other, cannot reproduce this defect.
    @Test("after closing the panel and reopening on a new port — report lands on the new port, no leftover old port")
    func reopeningWithDifferentPortAfterCloseShowsNewPortNotStale() async {
        let runner = PortEchoingRunner()
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: SilentTerminator(),
                                   panes: { [:] }, sessionNames: { [:] },
                                   pollInterval: .milliseconds(30))
        m.onPanelOpenChanged = { [weak m] open in m?.setPollingEnabled(open) }

        m.openPanel(port: 13000)
        #expect(await waitUntil { m.report?.port == 13000 }, "precondition does not hold")
        m.closePanel()

        m.openPanel(port: 14000)
        #expect(await waitUntil { m.report?.port == 14000 },
                "the panel should show the new port 14000 that the user just opened, not the leftover old port 13000")
        m.setPollingEnabled(false)
    }

    // MARK: - Task 2: commandChainText takes the basename

    @Test("the command chain takes the basename, not the whole path")
    func commandChainUsesBasename() {
        let chain: [ProcessFacts] = [
            .init(pid: 1, ppid: 2, user: "u",
                  command: "/Users/tester/.nvm/versions/node/v22.22.3/bin/node --require /x/y.cjs"),
            .init(pid: 2, ppid: 3, user: "u", command: "node tsx/dist/cli.mjs watch"),
            .init(pid: 3, ppid: 4, user: "u", command: "-zsh"),
        ]
        #expect(PortDetailView.commandChainText(chain) == "node ← node ← -zsh")
    }

    /// Re-review Important-4: in a case with chain length 1 `joined` naturally produces no separator,
    /// and is completely insensitive to the criterion "does it produce an empty segment" — any implementation (filtering or not) would
    /// pass (that case was therefore deleted). Here a three-element chain with an empty command in the middle really pins the property
    /// "produces no empty segment": without filtering it would produce `"node ←  ← -zsh"` (the
    /// concrete wrong shape measured by the review), and after filtering it should be `"node ← -zsh"` — the empty segment is skipped,
    /// and the two segments around it are joined directly by one separator, instead of the empty segment carrying a separator on each side.
    @Test("an empty command in the middle of the chain is filtered, producing no empty segment")
    func commandChainFiltersEmptySegmentInMiddle() {
        let chain: [ProcessFacts] = [
            .init(pid: 1, ppid: 2, user: "u", command: "node"),
            .init(pid: 2, ppid: 3, user: "u", command: ""),
            .init(pid: 3, ppid: 4, user: "u", command: "-zsh"),
        ]
        #expect(PortDetailView.commandChainText(chain) == "node ← -zsh")
    }
}
