import Foundation
import Testing
@testable import PortForensics

/// `SystemProcessRunner` is the only code in this target that really touches OS-level concurrency
/// (`Process`, two pipes, dedicated threads, signal escalation). `FakeRunner` can't cover it —
/// here the system's own `/bin/sh` (with its builtin `echo`/`while`/`trap`) is used specifically
/// to drive real child processes and verify that in three scenarios — large output, timeout (including SIGTERM being ignored, with SIGKILL
/// as the backstop), and a saturated cooperative thread pool — it neither lies, hangs, nor leaves orphans.
/// "The child process is really gone after the timeout" is asserted together by `sigtermIgnoredEscalatesToSigkill`:
/// it goes through the whole timeout → SIGTERM → SIGKILL sequence, which is harder than the SIGTERM-only path.
///
/// **Only the single executable `/bin/sh` is used**, never lsof/netstat/ps/docker/tmux —
/// the point of this boundary is to make these tests independent of "whether those tools are installed on the machine", repeatable and
/// deterministic; it is not "no external commands allowed", `SystemProcessRunner` is precisely the only place
/// allowed to run real commands (the production implementation).
///
/// **This file is the sole exception to the `ProcessRunner` "no shell wrapping" contract,
/// and it is deliberate**: the object under test is exactly the mechanism of "whether timeouts/signals get delivered",
/// which needs a child process that can play dead (`trap '' TERM`) and spew bytes wildly, and `/bin/sh` is
/// the only one readily available on the system. The cost must be written down: what the contract guards against is "the shell forks a grandchild,
/// SIGKILL hits only the shell itself, and the grandchild holds the pipe" (the measured phenomenon recorded in the comment in `sigtermIgnoredEscalatesToSigkill`).
///
/// So the rule of this file is: **whenever the script ends with a command that may be interrupted by the timeout, write
/// `exec` explicitly**. Omitting it often works too — `sh -c` has an implicit exec optimization for "the last (or only) simple command"
/// — but that is an implementation detail, not a contract; relying on it would stake
/// the correctness of these tests on some optimization of `/bin/sh`. The only one without `exec` is
/// `largeOutputOnBothStreamsDoesNotDeadlock`: it is a multi-statement script that can't be exec'd,
/// and it uses only shell builtins (`echo`/`while`) throughout, never forks, and won't be interrupted by the timeout.
///
/// **Every child-process test is wrapped in `withDeadline`**: these three tests specifically verify that "the timeout mechanism itself doesn't
/// fail", and if the object under test really regressed into failure, `await runner.run(...)` in the test
/// could take a long time to return. I tried Swift Testing's own `.timeLimit` trait, but
/// in this toolchain version `TimeLimitTrait.Duration` marks `.seconds` as
/// unavailable ("Time limit must be specified in minutes"), the finest granularity being
/// minutes, short of the second-level precision needed here, so the hand-written deadline race below is used instead.
///
/// **`withDeadline` gives the correct verdict, not a wall-clock upper bound** — see its own
/// doc comment for details. What really guarantees "this test won't hang without end" is the hard rule below:
/// **every child command started by any test in this file must be one that exits on its own** (this file uses
/// `sleep N` throughout, never commands that hang indefinitely). If the object under test really regresses into failure,
/// `withDeadline` only honestly returns "late" rather than stopping the test early — the hang time
/// directly equals the child command's own lifetime, not the number written in the deadline parameter (during the mutation review of the I1/I3
/// guards about 60s / 30s were observed respectively, matching exactly the natural
/// lifetime of `sleep 30`, see task-3-report.md). This rule is not an optional best practice; it is the only thing that keeps this file from
/// becoming a second case of "a stress load without its own time limit, orphaned and spinning for ten hours".
struct SystemProcessRunnerTests {
    private func pidFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("port-forensics-runner-test-\(UUID().uuidString).pid")
    }

    /// Polls until the pid disappears or times out. **Not content with looking only at `RunResult.timedOut`** —
    /// that field says "we stopped waiting", not "the process really died"; the two are
    /// different things in a world where SIGTERM is ignored and the SIGKILL backstop doesn't take effect either.
    private func waitUntilGone(pid: Int32, timeoutSeconds: Double = 3) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeoutSeconds))
        while kill(pid, 0) == 0, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Gives an async call a deadline, to decide "whether it counts as a timeout or as normal
    /// completion". **It doesn't bound wall-clock time, it only decides the verdict itself**: even if the body of `withTaskGroup`
    /// `return`s after `race.next()` yields the first result, Swift still waits for **all**
    /// child tasks to wind down before this `withTaskGroup` call actually returns; the `operation` child
    /// task hangs on `withCheckedContinuation`, which is `resume`d by a bare `Thread` started
    /// inside `SystemProcessRunner` (exactly the means of the I1 fix), and a `Thread`
    /// doesn't respond to `Task` cancellation, so `race.cancelAll()` can't reach it. So when `operation`
    /// is slow to finish, `withDeadline` will **correctly** judge it a timeout (getting `nil`),
    /// but that `nil` itself also has to wait until the `operation` child task really finishes before it can be returned to
    /// the caller — the deadline only decides "whether the final result is nil", not "when
    /// that result can be had". Measured: an uncancellable `operation` running 15 seconds with a
    /// 3-second deadline gives the right verdict (`nil`), but the moment it actually returns to the caller is
    /// 15.01 seconds, not 3.
    ///
    /// What really guarantees "this test won't hang without end" is the rule at the top of the type —
    /// the child command run in every `operation` in this file is a `sleep N` that exits on its own;
    /// `withDeadline` is only responsible for giving the correct verdict after they exit, not for making them
    /// exit early.
    private func withDeadline<T: Sendable>(
        _ seconds: Double,
        operation: @escaping @Sendable () async -> T
    ) async -> T? {
        await withTaskGroup(of: T?.self) { race in
            race.addTask { await operation() }
            race.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first = await race.next()!
            race.cancelAll()
            return first
        }
    }

    @Test("Large output on both stdout and stderr doesn't deadlock, and the bytes on both sides are read in full")
    func largeOutputOnBothStreamsDoesNotDeadlock() async {
        // // Pure /bin/sh builtin syntax (echo/while) produces >1.2MB of output, independent of external tools;
        // // fill stderr first and then stdout, regression-testing the previously fixed problem that "reading two pipes
        // // in sequence deadlocks when a buffer fills up".
        let filler = String(repeating: "0123456789", count: 6) // 60 bytes, digits only, safe to put inside single quotes
        let script = """
        i=0
        while [ $i -lt 20000 ]; do echo '\(filler)' >&2; i=$((i+1)); done
        i=0
        while [ $i -lt 20000 ]; do echo '\(filler)'; i=$((i+1)); done
        """
        let runner = SystemProcessRunner()
        let outcome = await withDeadline(20) {
            await runner.run("/bin/sh", ["-c", script], timeout: .seconds(10))
        }
        guard let result = outcome else {
            Issue.record("Didn't return within 20 seconds — run()'s own 10-second timeout parameter didn't take effect")
            return
        }
        #expect(result.timedOut == false)
        #expect(result.exitCode == 0)
        #expect(result.stdout.utf8.count >= 1_200_000)
        #expect(result.stderr.utf8.count >= 1_200_000)
    }

    @Test("A child that ignores SIGTERM is backstopped by SIGKILL instead of hanging forever")
    func sigtermIgnoredEscalatesToSigkill() async throws {
        let pidURL = pidFile()
        defer { try? FileManager.default.removeItem(at: pidURL) }
        let runner = SystemProcessRunner()

        let clock = ContinuousClock()
        let start = clock.now
        // // The last command uses `exec`, so that sh's process image is replaced directly by sleep (the same
        // // pid, no forked child). This isn't to force a green: running with `;` in sequence
        // // (without exec) makes sh fork a sleep child that inherits the same write end of
        // // the pipe — SIGKILL hits only sh's own pid, and the orphaned sleep child would
        // // live on its own for the full 30 seconds, holding the pipe throughout, so run() would stay stuck until sleep
        // // ends, even though the "kill" action itself had taken effect. This is a real phenomenon I first hit measuring this test with the
        // // version without exec (details in task-3-report.md),
        // // not the scenario this I3 fix is meant to cover — the lsof/
        // // netstat/ps/docker that `PortInspector` actually calls are all direct single-process invocations, never via a shell,
        // // and don't trigger this path; to make SIGKILL punch through to descendants forked by the shell,
        // // the child would have to be put in its own process group and the signal sent to the whole group, which is a bigger change
        // // than the scope authorized this round, see the concerns given to you in the report. Here exec precisely isolates
        // // the one thing I3 itself must guarantee: "a single-process child that ignores SIGTERM gets reaped by SIGKILL".
        let outcome = await withDeadline(15) {
            await runner.run("/bin/sh",
                             ["-c", "trap '' TERM; echo $$ > '\(pidURL.path)'; exec sleep 30"],
                             timeout: .seconds(1))
        }
        let elapsed = clock.now - start
        guard let result = outcome else {
            Issue.record("Didn't return within 15 seconds — the SIGKILL backstop didn't take effect, run() is stuck"); return
        }
        #expect(result.timedOut == true)
        // // Timeout 1s + SIGKILL grace period 1s = about 2s when idle. Without the backstop run() stays stuck until
        // // sleep 30 ends, and that isn't a "timeout", it is a fake timeout. The bound only has to tell 2s from 30s:
        // // 5s was too tight for a loaded CI runner (5.27s with 945 tests in parallel, 2026-12-22).
        #expect(elapsed < .seconds(10))

        let pidText = try String(contentsOf: pidURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(Int32(pidText))
        await waitUntilGone(pid: pid)
        #expect(kill(pid, 0) != 0, "After SIGTERM is ignored, SIGKILL should have reaped it")
    }

    // // This is the I1 regression guard, and the most important of these: I1's failure mode is
    // // "hang indefinitely without an error", not an ordinary assertion failure. What `withDeadline` guarantees is
    // // "the verdict will eventually be right" (it judges negative on a real regression), **not** "how quickly the verdict arrives" —
    // // see the measured numbers in the `withDeadline` doc comment: on a real regression this test would stay stuck
    // // until n queued `sleep 30` finish running, not 20 seconds (about
    // // 60 seconds measured during the mutation review, see task-3-report.md). What really guarantees "won't hang indefinitely" is that the n
    // // child commands themselves are all sleeps that exit on their own; this test must not be changed to commands that don't exit on their own.
    // // This test itself judging negative (Issue.record) means cooperative thread pool starvation is back.
    @Test("Saturation doesn't defeat it: when concurrency exceeds the core count, timeouts still all take effect")
    func timeoutSurvivesPoolSaturation() async {
        let n = ProcessInfo.processInfo.activeProcessorCount * 2
        let runner = SystemProcessRunner()
        let clock = ContinuousClock()
        let start = clock.now

        let outcome = await withDeadline(20) {
            await withTaskGroup(of: RunResult.self) { group in
                for _ in 0..<n {
                    group.addTask {
                        // // `exec` is not optional: without it everything rests on `sh -c`'s implicit exec optimization for a single simple
                        // // command, and the day that doesn't hold, every one of these n
                        // // would leave an orphan sleep holding the pipe, and `run()` would stay stuck until
                        // // it dies naturally — exactly the pitfall that `sigtermIgnoredEscalatesToSigkill` in the same file
                        // // avoids by adding `exec`. See the rule in the file header.
                        await runner.run("/bin/sh", ["-c", "exec sleep 30"], timeout: .seconds(1))
                    }
                }
                var all: [RunResult] = []
                for await r in group { all.append(r) }
                return all
            }
        }

        let elapsed = clock.now - start
        guard let results = outcome else {
            Issue.record("Not all returned within 20 seconds — cooperative thread pool starvation is back, the I1 fix has failed")
            return
        }
        #expect(results.count == n)
        #expect(results.allSatisfy { $0.timedOut == true })
        // // The old way (the blocking body running directly on the cooperative thread pool) at this concurrency would hang beyond
        // // the watchdog/timeout mechanism; the measured evidence from before the fix is in task-3-report.md.
        // // Leave ample margin here: timeout 1s + scheduling jitter, everything must return within 10s.
        #expect(elapsed < .seconds(10))
    }

    @Test("When an environment is passed in, the child uses it and doesn't inherit this process's environment")
    func usesGivenEnvironment() async {
        let result = await SystemProcessRunner(environment: ["IMUX_PROBE": "42"])
            .run("/usr/bin/printenv", ["IMUX_PROBE"], timeout: .seconds(5))
        #expect(result.exitCode == 0)
        #expect(result.stdout == "42\n")
    }
}
