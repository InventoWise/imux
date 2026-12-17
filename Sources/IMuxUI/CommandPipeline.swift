import Foundation
import TmuxCore

/// The sole outlet of all fire-and-forget commands. A single-consumer pump = strict FIFO:
/// a command yielded first definitely reaches tmux first.
///
/// Extracted from `IMuxSession`, and neither reason is "the file is too long":
/// 1. **Reset correctness comes from structure, not discipline**. It used to be five fields in IMuxSession that all had to be remembered
///    and reset together (continuation / pump / enqueuedSeq / completedSeq /
///    barrierWaiters); miss any one, and after a reconnect `drain()` would wait for a
///    sequence number that never arrives — the symptom was a hang on switching tabs. Now "a new instance per connection" folds the reset of these five fields
///    into one assignment: nothing to forget, nothing to miss.
/// 2. **The runner is injectable**. Ordering and barrier semantics are all the value of this pipeline, and verifying them
///    used to require starting a real tmux server; with an injected runner they can be unit tested directly.
///
/// `drain()` is the barrier of the cross-command path "open the stream before capture" (§15.4); that comment was bought with
/// a real bug and was moved over verbatim from `IMuxSession.drainCommands`.
@MainActor
final class CommandPipeline {
    typealias Runner = @MainActor (String) async throws -> Void

    /// Enqueue sequence number / the sequence number already answered by tmux. The difference is "commands still in flight",
    /// and `drain()` relies on it to build a happens-before between the pipeline and the direct `client.run`.
    /// Both are `private(set)` rather than `private`: **tests need to read them**.
    /// The symptom of the invariant "sequence numbers must reset with the connection" (after a reconnect drain waits
    /// N extra commands forever) shows only when "the pipeline still has commands queued at the moment the connection dies", and that is
    /// a race that cannot be constructed reliably (measured: on the normal path the counts are balanced 3/3 at the instant of death).
    /// Asserting the invariant itself is the only way worthy of this criterion, and the reason is the same as
    /// for `selectionGeneration`.
    private(set) var enqueuedSeq = 0
    private(set) var completedSeq = 0

    /// A single command with no answer past this duration = a **connection fault**, not "this command is slow".
    ///
    /// The default of 10s is not made up: Phase 0 measured the tmux command round trip at p99 = 1.39ms, which is four
    /// orders of magnitude of headroom — when it really fires it cannot be "it happened to be slow this time". tmux runs on a local unix socket
    /// and drops no packets, so no answer has only one explanation: the server died or the protocol broke.
    ///
    /// **Deliberately no retry**. A retry only pushes the truth back by N × 10s, during which the UI stays stuck as before.
    let commandTimeout: Duration

    /// The production default. Written as a named constant rather than literals scattered in two places: the default argument of `IMuxSession.init`
    /// has to reference it, and a `.seconds(10)` written on each side will diverge sooner or later, and on the day they diverge
    /// the question "does the E2E verify the production configuration" has no answer.
    static let defaultCommandTimeout: Duration = .seconds(10)
    /// Callback after declaring the connection dead. The argument is the command that timed out, **for diagnosis only** — wiring code must not put it into
    /// user-facing text: what runs in the pipeline includes `TmuxInput.rawCommand`, which holds bytes the user
    /// typed verbatim into the terminal (passwords included).
    var onStall: (@MainActor (String) -> Void)?

    private var commands: AsyncStream<String>.Continuation?
    private var pump: Task<Void, Never>?
    /// Whether the pump has been started. `pump == nil` cannot stand in for it: after `shutdown()` pump is also nil,
    /// and at that time **the sequence numbers are already unbalanced** (closing a connection that still has queued commands is the normal case),
    /// so starting again would make the first `drain()` wait for that historical difference — exactly the
    /// "after reconnect drain waits extra forever" this type exists to eliminate. See the precondition in `start()`.
    private var didStart = false
    /// The verdict slot of the race: whichever of the runner and the timer arrives first takes it off and resumes.
    /// The pump is a single consumer with only one command in flight at a time, so one field is enough.
    private var raceDecision: CheckedContinuation<Bool, Never>?
    /// The ticket number of this round of the race.
    ///
    /// `raceDecision == nil` alone cannot block **crosstalk**: the closing `timer?.cancel()` of `runRacingTimeout`
    /// is ineffective against a timer that "has slept its full duration and is queued waiting for the MainActor"
    /// — its `Task.sleep` has already returned, `catch` will not fire, and the next hop
    /// runs as usual. If before this hop lands the pump has already started the next command and hung a new verdict slot,
    /// that command, which has run only a few milliseconds, would be declared dead by the previous one's timer, and the connection would drop on the spot.
    ///
    /// Unreachable in production: Phase 0 measured the tmux command round trip at p99 = 1.39ms against a 10s timeout,
    /// so for the timer to "sleep exactly its full duration" it would first have to lose by four orders of magnitude. But a single integer turns the criterion from
    /// "probabilistically unreachable" into "structurally impossible" — the arbiter brings the ticket number of its own round,
    /// and when it does not match, it does not rule. `shutdown()` is the exception: it always carries the current number and must be able to win.
    private var raceToken = 0
    /// Read only inside the pump and never passed across isolation domains — `shutdown()` removing it amounts to "this pipeline
    /// sends no more commands".
    private var runner: Runner?
    private var barrierWaiters:
        [(seq: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(commandTimeout: Duration = CommandPipeline.defaultCommandTimeout) {
        self.commandTimeout = commandTimeout
    }

    /// Start the single-consumer pump. **One instance starts only once** — a reconnect gets a new instance (see the type comment).
    ///
    /// The old implementation spawned a detached Task per command; whoever hopped to the client actor first arrived first,
    /// with no ordering guarantee; prerequisite commands such as "re-select the window must precede the input bytes" failed right here.
    /// A single-consumer loop pins the ordering down.
    ///
    /// **A second call blows up on the spot**, rather than "quietly shut itself down and start over". Crash over swallow, because
    /// every failure shape of a second start is silent: the old pump is never cancelled and still holds `self`, while
    /// `self.runner` already points at the new connection — commands queued in the old stream would hit the new client (the original bug of §15.4);
    /// the two pumps would each `completedSeq += 1`, so `drain()` returns early,
    /// and "open the stream before capture" fails. None of these symptoms show up near the crash site. And shutting itself down
    /// would demote "one instance starts only once" from an invariant to a suggestion that can be violated — all the value of this type
    /// rests on that invariant (see item 1 of the type comment).
    /// The production path has only one call site, `IMuxSession.connect()`, and it builds a new instance every time,
    /// so this is a tripwire for future refactors, not a runtime state check.
    func start(runner: @escaping Runner) {
        precondition(!didStart, "CommandPipeline instance can only be started once — use a new instance when reconnecting")
        didStart = true
        self.runner = runner
        let (stream, continuation) = AsyncStream.makeStream(of: String.self)
        commands = continuation
        pump = Task { @MainActor [weak self] in
            for await command in stream {
                // Already shut down: `finish()` only means "accept no new ones"; commands queued in the stream
                // are still delivered here, and they belong to a connection that has been torn down — sending them would be
                // hitting the new connection's client with the old connection's commands. This used to be blocked by IMuxSession's
                // `connectionEpoch` guard, and now by the instance's own closed state:
                // the same thing, no longer depending on an external generation.
                guard let self, let runner = self.runner else { break }
                if await self.runRacingTimeout(command, runner: runner) {
                    // During this round trip the pipeline may have been shut down **externally** (reconnect and the `%exit`
                    // disconnect cleanup both get here). Then this timeout belongs to a connection already torn down, and reporting it
                    // would make the wiring drop the **newly built connection** right now — the same class of error as the whole set of
                    // "old tasks that wake up too late" in `IMuxSession`.
                    // `runner == nil` is the criterion for "this pipeline is closed" (shutdown removes
                    // the runner, see the ⚠️ passage below), so there is no need to bring in another generation.
                    //
                    // ⚠️ This line and the `settleRace(false)` in `shutdown()` **look duplicated
                    // but each guards its own window**: settleRace covers "the pump is still hung on the race when
                    // shutdown happens", this line covers "shutdown happens only at the instant after the timer has fired and before the pump is scheduled back" —
                    // settleRace cannot reach the latter (the verdict slot is already empty),
                    // and the pump wakes up as usual with timedOut=true. Mutation testing measured: deleting either one alone leaves every test green,
                    // only deleting both goes red. Do not delete it as redundant.
                    guard self.runner != nil else { break }
                    self.noteStall(command)
                    return
                }
                // shutdown may have happened during this round trip. No need for another guard as before:
                // the sequence numbers and the barrier are both **this instance's own**, and no one reads them now,
                // so this extra increment cannot affect the new connection (they used to be shared fields, hence the guard).
                self.completedSeq += 1
                self.releaseBarriers()
            }
            // The pipeline stopped: barriers still waiting must be released, otherwise the caller hangs forever.
            // Release only **this instance's own** waiters, so it naturally cannot touch those the new connection just hung on
            // — this used to need the generation guard to guarantee the same thing.
            self?.releaseAllBarriers()
        }
    }

    /// Run one command, racing it against the timeout timer. Returns true = timed out (declare the connection dead).
    ///
    /// **Why not `withTaskGroup`**: a structured task group **waits for all child tasks** on scope exit,
    /// whereas what is wanted here is precisely "drop the still-hanging runner and walk away". A runner that hangs and
    /// ignores cancellation is the cause of this debt (`client.run` is stuck on one tmux round trip and `cancel()`
    /// cannot pull it out); using a group only moves the permanent hang from the pump to the group's scope exit, fixing nothing.
    /// So it is two unstructured Tasks + a "first to arrive decides" continuation.
    private func runRacingTimeout(_ command: String, runner: @escaping Runner) async -> Bool {
        var work: Task<Void, Never>? = nil
        var timer: Task<Void, Never>? = nil
        raceToken += 1
        let token = raceToken
        let timedOut = await withCheckedContinuation { (decision: CheckedContinuation<Bool, Never>) in
            // Hang the verdict slot first, then start the two child tasks. Both child tasks are MainActor-isolated and cannot run before this function
            // suspends — but writing the order as "hang first, then start" removes any need to rely on that reasoning.
            raceDecision = decision
            work = Task { @MainActor [weak self] in
                try? await runner(command)
                self?.settleRace(timedOut: false, token: token)
            }
            timer = Task { @MainActor [weak self] in
                guard let self else { return }
                // Must be `do/catch` rather than `try?`: `Task.sleep` **responds to cancellation** and throws
                // `CancellationError` when cancelled. Writing `try?` would send "cancelled" and "really slept the full time"
                // down the same path, so every normally completed command would immediately be followed by a false timeout report.
                do { try await Task.sleep(for: self.commandTimeout) } catch { return }
                self.settleRace(timedOut: true, token: token)
            }
        }
        // Clean up the loser on the spot.
        // - Timer: if not cut when the runner wins, every command leaves an orphan that sleeps the full commandTimeout
        //   — the GUI sends one command per keystroke, so they pile up into a heap.
        // - Runner: still alive only when woken by a timeout / shutdown; it most likely ignores cancellation, and that does not matter
        //   — the pump is about to exit, and the corpse is collected by `client.disconnect()` on the disconnect path.
        //   On the path where the runner won itself it has long finished, and `cancel()` is a no-op.
        timer?.cancel()
        work?.cancel()
        return timedOut
    }

    /// Race verdict: the first to arrive takes the continuation off and resumes; the later one sees nil and returns silently.
    /// `shutdown()` also goes through here — it is the third party that may arrive first.
    ///
    /// `token` blocks the **previous round's** arbiter (an old timer that was queued on the MainActor only after sleeping its full duration),
    /// for the reason see `raceToken`. A nil verdict slot only says "this round has already been decided",
    /// not "the one arriving belongs to this round".
    private func settleRace(timedOut: Bool, token: Int) {
        guard token == raceToken, let decision = raceDecision else { return }
        raceDecision = nil
        decision.resume(returning: timedOut)
    }

    /// Declare the connection dead. The order is load-bearing: **shutdown first, then the callback**.
    ///
    /// Shutting down first has two effects that cannot be dropped: one is to release every hanging `drain()` on the spot
    /// (`drain` is on the critical path of switching tabs; not releasing it is this debt's original symptom — the UI hanging permanently);
    /// the other is to make everything that happens inside the callback land on a pipeline that is **already closed**. The wiring goes through the disconnect cleanup,
    /// and on that path there is still `enqueue` (the new PaneController's sendCommand) and `drain`
    /// (an in-flight `completeEpisode`) — once the pipeline is closed they are a silent no-op and an immediate return,
    /// so no more commands go to a connection declared dead, and nothing hangs.
    private func noteStall(_ command: String) {
        // The raw command text does not go into the log, for the reason see `ProtocolLog`.
        ProtocolLog.logger.error("Pipeline command timed out with no reply, declaring a connection fault (command #\(self.enqueuedSeq) enqueued)")
        shutdown()
        onStall?(command)
    }

    /// Enqueue one fire-and-forget command.
    func enqueue(_ command: String) {
        // The pipeline is not built yet (before start) or is closed: drop it outright.
        // This must return early rather than just letting yield spin — otherwise enqueuedSeq would run ahead by one
        // command that will never be processed, and drain() would wait forever.
        guard let commands else { return }
        enqueuedSeq += 1
        commands.yield(command)
    }

    /// Wait until "all commands enqueued up to now have been answered by tmux".
    ///
    /// This is the seam of §15.4 "open the stream before capture" between the two command paths. `-A on` goes through the pipeline,
    /// while the `capture-pane` inside `PaneStateRestorer` goes through the direct `client.run`, and between the two
    /// there was originally no happens-before: when `pendingSize == nil` (the normal case each time the GUI switches tabs,
    /// the view was just created and has not been laid out), there is not a single suspension point between enqueue and restore,
    /// and the two commands compete for TmuxCommandQueue at the same time.
    /// The consequence of losing the race was pinned down by the T0 measurement: while a pane is off, tmux does not even update its internal grid,
    /// and capture gets the stale screen frozen at the moment of switching away — a user switching back to a tab with a background task
    /// sees a screen from minutes ago.
    ///
    /// It cannot be changed to a direct `client.run("-A on")`: `beginEpisode`'s `-A off` is still in the pipeline,
    /// and when the same pane is switched away and back quickly, the direct `on` overtakes the `off` in the pipeline,
    /// and the pane's stream is closed permanently = all black. So it is "enter the pipeline + wait to be dequeued", not "bypass the pipeline".
    func drain() async {
        guard commands != nil else { return }
        let target = enqueuedSeq
        guard completedSeq < target else { return }
        await withCheckedContinuation { continuation in
            barrierWaiters.append((seq: target, continuation: continuation))
        }
    }

    /// finish the stream + stop the pump + **remove the runner** + release all barrier waiters. Idempotent.
    ///
    /// ⚠️ `runner = nil` is the **load-bearing wall of the "new instance means reset" equivalence argument, not a
    /// tidy-up nicety at cleanup** — the review independently re-verified this one. Do not delete it as optional:
    /// `AsyncStream.finish()` only means "accept no new ones"; commands already yielded into the buffer **are still
    /// delivered to the consumer**; and the runner evaluates `self.client` only **at call time**, by which `client`
    /// already points at the **new connection**. Without removing the runner, commands backlogged on the old connection would hit the new client
    /// — exactly the original bug of §15.4 (`-A off` overtaking `-A on`, the pane's stream closed permanently = all black).
    /// The original implementation blocked this with IMuxSession's `connectionEpoch` guard; the epoch guard could be deleted
    /// because this line took over. Only one of the two may stay; it cannot be neither.
    func shutdown() {
        commands?.finish()
        commands = nil
        pump?.cancel()
        pump = nil
        // `cancel()` cannot pull a pump that is hung on a tmux round trip; remove the runner, and after it wakes
        // it will not send the few commands queued in the stream (reason in the ⚠️ above).
        runner = nil
        // The pump is very likely hung on some command's race right now, and `withCheckedContinuation`
        // **does not respond to cancellation** — the `pump?.cancel()` above cannot wake it. Without a verdict it would stay
        // hung until the timer fires (at most commandTimeout) before finding out it is void, and meanwhile that timer
        // stays alive too. Decide it as "did not time out": after the pump wakes the runner is already removed, the next round's guard exits
        // on the spot, and when `runRacingTimeout` winds up it cancels both the timer and the runner.
        // Use the current ticket number — shutdown always belongs to "this round right now" and must be able to win.
        settleRace(timedOut: false, token: raceToken)
        // The pipeline has stopped; callers waiting on the barrier must be released, otherwise select hangs permanently.
        // If this line is deleted, on an external shutdown the pump would still be woken by the `settleRace` above and dequeue and release on its own;
        // but on the path that declares death the pump goes straight to `return` after `noteStall` and never reaches the loop tail's
        // `releaseAllBarriers()`, so the caller hangs permanently. Mutation testing measured (2026-09-14): deleting only this line,
        // `drainReleasedAfterStall` goes red while `shutdownReleasesWaiters` stays green; deleting it together with `settleRace`,
        // both go red.
        releaseAllBarriers()
    }

    private func releaseBarriers() {
        let reached = completedSeq
        let ready = barrierWaiters.filter { $0.seq <= reached }
        guard !ready.isEmpty else { return }
        barrierWaiters.removeAll { $0.seq <= reached }
        for waiter in ready { waiter.continuation.resume() }
    }

    /// Fallback release when the pipeline stalls. Clear first and then resume; repeated calls are safe.
    private func releaseAllBarriers() {
        let waiting = barrierWaiters
        barrierWaiters = []
        for waiter in waiting { waiter.continuation.resume() }
    }
}
