import Foundation

public struct RunResult: Equatable, Sendable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32
    /// A timeout **must be kept apart from "ran to completion but produced no output"**: the former must report "probe unavailable",
    /// the latter is "nobody is listening on this port". Conflating them turns don't-know into none.
    public let timedOut: Bool

    public init(stdout: String, stderr: String, exitCode: Int32, timedOut: Bool) {
        self.stdout = stdout; self.stderr = stderr
        self.exitCode = exitCode; self.timedOut = timedOut
    }
}

/// **Contract: `executable` must be a directly executable file; shell wrapping is not accepted**
/// (for example `["/bin/sh", "-c", "cmd1; cmd2"]`, which makes the shell fork child processes again,
/// is not supported). Reason: the timeout backstop of `SystemProcessRunner` sends SIGTERM/SIGKILL only to the single pid that
/// the `Process` corresponds to directly, and doesn't propagate to the grandchildren it forked itself
/// — if a child forked by the shell inherits the stdout/stderr pipes and doesn't exit on its own,
/// then even after the shell itself is killed, that orphaned child keeps holding the pipes,
/// and `run()` stays stuck until it exits naturally (the real phenomenon first hit when writing the
/// SIGTERM test in `SystemProcessRunnerTests`, details in task-3-report.md).
/// The four probes of `PortInspector` today (lsof/netstat/ps/docker) are all direct
/// single-process invocations and naturally satisfy this contract.
public protocol ProcessRunner: Sendable {
    func run(_ executable: String, _ arguments: [String], timeout: Duration) async -> RunResult
}

public protocol ProcessTerminator: Sendable {
    /// - Returns: whether the signal was delivered (false is mostly EPERM/ESRCH).
    func terminate(pid: Int32, signal: Int32) -> Bool
}

/// Production implementation. **Always inject a fake in tests** — the sole reason this boundary exists is to keep
/// "running external commands" and "sending signals" forever out of reach of unit tests (the concurrency correctness of `SystemProcessRunner`
/// itself is covered separately by `SystemProcessRunnerTests` using `/bin/sh`/`/bin/echo`,
/// which isn't an exception — it has nothing to do with what this probe is meant to test, "parsing the output of lsof/netstat/ps/docker",
/// and is a different matter).
public struct SystemProcessRunner: ProcessRunner {
    /// The child's full environment; nil means inherit this process (the original behavior). When the command notebook starts from scratch it has to bring up a tmux server,
    /// and the server passes this environment to all later panes, so a UTF-8 locale must be addable (see `TmuxBootstrap`).
    private let environment: [String: String]?

    public init(environment: [String: String]? = nil) { self.environment = environment }

    public func run(_ executable: String, _ arguments: [String],
                    timeout: Duration) async -> RunResult {
        let box = ProcessBox(environment: environment)
        return await withTaskGroup(of: RunResult?.self) { group in
            group.addTask { await box.runOffPool(executable, arguments) }
            group.addTask {
                try? await Task.sleep(for: timeout)
                box.requestKill()
                // // Only responsible for interrupting the process, doesn't produce an outcome — after terminate
                // // the one above returns at once with timedOut: true.
                return nil
            }
            while let next = await group.next() {
                if let result = next {
                    group.cancelAll()
                    return result
                }
            }
            return RunResult(stdout: "", stderr: "", exitCode: -1, timedOut: true)
        }
    }
}

/// `Process` is not `Sendable`, and "run" and "kill" necessarily land on two tasks. It is enclosed with a lock,
/// the same kind of trade-off as `@unchecked Sendable` on `TerminalSnapshot`: the discipline is guaranteed by the type
/// itself, and the compiler can't see it.
private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private let environment: [String: String]?
    private var process: Process?
    /// Whether the timeout has happened. **It exists independently of whether the `process` field has been written** —
    /// between `process.run()` succeeding and `self.process = process` taking the lock there is a window in which nobody
    /// can kill (see the re-check in `runToCompletion` below), and this flag must be recorded correctly during
    /// that window too, without depending on whether `process` is in place.
    private var killRequested = false
    private var stderrData = Data()

    init(environment: [String: String]?) { self.environment = environment }

    /// `terminate()` sends SIGTERM, which a child may choose to ignore (`trap '' TERM`).
    /// If it is still running after the grace period, SIGKILL — SIGKILL can't be ignored, and is the only means that guarantees
    /// "the process will certainly exit after the timeout"; otherwise a thread would hang forever and an orphan would be left.
    private static let killGracePeriod: TimeInterval = 1.0

    /// Runs the blocking body off the cooperative thread pool. "`runToCompletion` is capped by the timeout (2 seconds),
    /// so it is acceptable to block a cooperative pool thread" is circular reasoning: **the timeout itself also depends on
    /// a cooperative pool thread to run the continuation of `Task.sleep`** — when the number of concurrent `run()` calls reaches
    /// `activeProcessorCount`, the cooperative pool is saturated, and even the continuation of a purely waiting `Task.sleep`
    /// can't get a slot, so the "timeout" safety net fails first. Explicitly starting an OS thread with `Thread`,
    /// not bound by the cooperative pool's concurrency limit, to run the blocking body, with `withCheckedContinuation`
    /// bridging back into the async world — the task in the cooperative pool just suspends waiting for the continuation and occupies no thread.
    ///
    /// Using `Thread` rather than a custom `DispatchQueue`: **not because a custom queue can't do it**
    /// — a private **serial** `DispatchQueue(label:).async` works equally well, taking threads from
    /// libdispatch's overcommit root queue, not bound by a capacity limit like the cooperative pool's
    /// (this was verified separately by measurement: n=12/24/40 all returned normally within 2.1–2.2s,
    /// the same effect as the `Thread` approach). `Thread` was chosen only to avoid depending on
    /// the libdispatch internal detail of "which root queue a private serial queue takes its threads from"; `Thread` unconditionally starts a new OS thread,
    /// with the same effect and without needing to know
    /// that detail. **What really doesn't work is `DispatchQueue.global(qos:)`** — it is
    /// a shared **concurrent** queue with a non-overcommit capacity limit, with the same "can't get a slot once saturated" risk
    /// as the cooperative thread pool, and it is exactly the reason the stderr-reading part below
    /// was ruined by the same starvation when it used it. The cost of `Thread` is that under high concurrency it really starts
    /// many threads, but this probe's call volume (a few commands per port check) is nowhere near enough for
    /// that cost to become a problem.
    func runOffPool(_ executable: String, _ arguments: [String]) async -> RunResult {
        await withCheckedContinuation { continuation in
            Thread { [self] in
                continuation.resume(returning: self.runToCompletion(executable, arguments))
            }.start()
        }
    }

    private func runToCompletion(_ executable: String, _ arguments: [String]) -> RunResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch {
            return RunResult(stdout: "", stderr: "\(error)", exitCode: -1, timedOut: false)
        }

        // // Between `run()` succeeding and taking the lock here, `requestKill()` may well have already run
        // // once and given up because `self.process` was still nil at the time — that
        // // request can't just vanish. Within the same lock, register `process` + re-read
        // // `killRequested`; if it is already marked, kill right here, leaving no window where it can't be killed.
        let shouldKillNow = lock.withLock {
            self.process = process
            return killRequested
        }
        if shouldKillNow { terminateWithGraceEscalation(process) }

        // // The two pipes must be read concurrently, and the execution environment carrying the concurrent reads likewise can't be limited by the capacity of the cooperative pool /
        // // non-overcommit global queue — same reasoning as the comment at the top of `runOffPool`:
        // // when the cooperative pool is saturated, `DispatchQueue.global(qos:)` can't get a thread either,
        // // and the fix of "reading two pipes concurrently" would itself be ruined by the same starvation,
        // // with the deadlock appearing as before. Switch to a dedicated `Thread`.
        let errHandle = err.fileHandleForReading
        let errDone = DispatchSemaphore(value: 0)
        Thread { [self] in
            let data = errHandle.readDataToEndOfFile()
            self.lock.withLock { self.stderrData = data }
            errDone.signal()
        }.start()

        let outData = out.fileHandleForReading.readDataToEndOfFile()
        errDone.wait()
        process.waitUntilExit()

        let errData = lock.withLock { stderrData }
        return RunResult(stdout: String(decoding: outData, as: UTF8.self),
                         stderr: String(decoding: errData, as: UTF8.self),
                         exitCode: process.terminationStatus,
                         timedOut: lock.withLock { killRequested })
    }

    /// Called by the timeout task — **including the case where it is cancelled because `run()` already got the real result and
    /// `group.cancelAll()` was called**: after `try? await Task.sleep` swallows
    /// `CancellationError` it still executes down to here, and `killRequested` is
    /// set to true unconditionally, even if this call didn't actually time out. **Harmless today, but that
    /// "harmless" is held up by call order, not guaranteed by the type**: `RunResult.timedOut`
    /// has already been read from `runToCompletion` and constructed before this cancellation path runs
    /// (`group.cancelAll()` in `SystemProcessRunner.run` executes before `return`),
    /// and `terminateWithGraceEscalation` also has a `process.isRunning`
    /// guard as a backstop (when the process has already exited normally it is skipped, with no wrongful kill). But if in future a
    /// second piece of code reads the same `ProcessBox`'s `killRequested` after this `run()` call ends,
    /// it would read a semantically invalid `true` — at present
    /// `ProcessBox` is a one-off object created anew for every `run()` call, so this risk still
    /// has no real entry point, but if that changes in future, this must be re-examined.
    ///
    /// First unconditionally commit the intent "to kill" into the lock — even if the `process` field hasn't been written yet,
    /// the intent won't be lost: the re-check in `runToCompletion` will read it and kill after the fact.
    func requestKill() {
        let target: Process? = lock.withLock {
            killRequested = true
            return process
        }
        if let target { terminateWithGraceEscalation(target) }
    }

    /// After SIGTERM, start a separate thread to watch; if it is still running within the grace period, SIGKILL. A separate
    /// thread rather than a synchronous wait in place, because the callers (`requestKill`/
    /// the after-the-fact kill branch in `runToCompletion`) must not be held up by this grace period of up to 1 second —
    /// holding up `requestKill` would stall the timeout task that triggered it, and in turn delay the moment
    /// the whole `withTaskGroup` gets its result early.
    private func terminateWithGraceEscalation(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        Thread {
            Thread.sleep(forTimeInterval: Self.killGracePeriod)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }.start()
    }
}

public struct SystemProcessTerminator: ProcessTerminator {
    public init() {}
    public func terminate(pid: Int32, signal: Int32) -> Bool {
        kill(pid, signal) == 0
    }
}
