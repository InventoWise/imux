import AppKit
import Foundation
import PortForensics
import SwiftTerm
import Testing
@testable import IMuxUI
@testable import TmuxCore

// `FakeRunner` / `RunResult.ok` etc. are defined in `PortForensicsTests` (`InspectorTests.swift`),
// but that is another test target and cannot be seen here — copied over, not reused across test targets.
struct FakeRunner: ProcessRunner {
    var responses: [String: RunResult]
    func run(_ executable: String, _ arguments: [String],
             timeout: Duration) async -> RunResult {
        let key = ([executable] + arguments).joined(separator: " ")
        for (needle, result) in responses where key.contains(needle) { return result }
        return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
    }
}

extension RunResult {
    static func ok(_ s: String) -> RunResult {
        RunResult(stdout: s, stderr: "", exitCode: 0, timedOut: false)
    }
    static let empty = RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
    static let timeout = RunResult(stdout: "", stderr: "", exitCode: -1, timedOut: true)
}

/// `lstart` gives a different answer between two calls (`nil` = that probe timed out) — specifically pins down
/// I2: `terminate()` must fetch `lstart` again, and must not reuse the copy cached into
/// `entry.startedAt` at `look()` time. `lsof`/`ps -axo` use the fixed `fixed` dictionary, consistent with the
/// semantics of `FakeRunner`, unchanged across the two probes — so neither the command name nor the user trips
/// `KillGuard` early, and only then can its start-time branch be examined alone.
final class SequencedLstartRunner: ProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private let fixed: [String: RunResult]
    private let lstartValues: [String?]
    private var callIndex = 0

    init(fixed: [String: RunResult], lstartValues: [String?]) {
        self.fixed = fixed
        self.lstartValues = lstartValues
    }

    func run(_ executable: String, _ arguments: [String],
             timeout: Duration) async -> RunResult {
        let key = ([executable] + arguments).joined(separator: " ")
        if key.contains("lstart") {
            return lock.withLock {
                let idx = Swift.min(callIndex, lstartValues.count - 1)
                callIndex += 1
                guard let value = lstartValues[idx] else {
                    return RunResult(stdout: "", stderr: "", exitCode: -1, timedOut: true)
                }
                return RunResult(stdout: value, stderr: "", exitCode: 0, timedOut: false)
            }
        }
        for (needle, result) in fixed where key.contains(needle) { return result }
        return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
    }
}

/// `ps -axo` (process tree) returns a series of preset values in call order — made for scenarios like "after sending SIGTERM, check again
/// a moment later, and the process may be gone by now / the probe itself failed". A call past the end
/// repeats the last value. `lsof`/`lstart` use fixed values, since this round's scenarios do not need them to change.
final class SequencedProcessTreeRunner: ProcessRunner, @unchecked Sendable {
    /// `.notFound` = the probe itself ran successfully, it is just that this pid is absent this time (really exited);
    /// `.timedOut` = the probe did not finish (`RunResult.timedOut == true`) — both look like "not found" in the output shape of
    /// `PortInspector.processTree()`, but for `PortForensicsModel.checkIdentity` they are two completely
    /// different conclusions, so they must be simulated separately.
    enum ProbeResult: Equatable {
        case found(String)
        case notFound
        case timedOut
    }

    private let lock = NSLock()
    private let lsof: RunResult
    private let lstart: RunResult
    private var psValues: [ProbeResult]
    private var callIndex = 0

    init(lsof: RunResult, lstart: RunResult = .empty, psValues: [ProbeResult]) {
        self.lsof = lsof
        self.lstart = lstart
        self.psValues = psValues
    }

    func run(_ executable: String, _ arguments: [String],
             timeout: Duration) async -> RunResult {
        let key = ([executable] + arguments).joined(separator: " ")
        if key.contains("lstart") { return lstart }
        if key.contains("lsof") { return lsof }
        if key.contains("ps -axo") {
            return lock.withLock {
                let idx = Swift.min(callIndex, psValues.count - 1)
                callIndex += 1
                switch psValues[idx] {
                case .found(let value):
                    return RunResult(stdout: value, stderr: "", exitCode: 0, timedOut: false)
                case .notFound:
                    // A real `ps -axo` does not go entirely empty just because one pid exited —
                    // there are at least other processes (launchd etc.). Use a fake process row unrelated to the target pid,
                    // so the "shape" of this output matches production: `checkIdentity`
                    // relies on the signal "the whole dictionary is empty" to guess "the probe probably timed out"
                    // (a real `ps -axo` almost never parses to nothing at all); if a truly empty dictionary were
                    // made here, that heuristic would misjudge it as "timed out" instead of
                    // "this pid is really gone".
                    return RunResult(stdout: "1 0 root launchd\n", stderr: "", exitCode: 0, timedOut: false)
                case .timedOut:
                    return RunResult(stdout: "", stderr: "", exitCode: -1, timedOut: true)
                }
            }
        }
        return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
    }
}

@MainActor
struct PortFlowTests {
    private func model(_ responses: [String: RunResult]) -> PortForensicsModel {
        PortForensicsModel(inspector: PortInspector(runner: FakeRunner(responses: responses)),
                           terminator: RecordingTerminator(),
                           panes: { [:] }, sessionNames: { [:] })
    }

    @Test("the notice bar can be dismissed, and dismissing it does not bring it back by itself")
    func bannerDismisses() {
        let m = model([:])
        m.observe(pane: "%0",
                  bytes: Array("listen EADDRINUSE: address already in use 0.0.0.0:13000\n".utf8))
        m.dismissBanner()
        #expect(m.banner == nil)
        m.observe(pane: "%0",
                  bytes: Array("listen EADDRINUSE: address already in use 0.0.0.0:13000\n".utf8))
        #expect(m.banner == nil)   // within the cooldown window
    }

    /// The terminate button is given only for same-user processes; other people's processes such as root's nginx do not get it.
    @Test("whether it can be terminated depends on the process owner", arguments: [
        // own node → can terminate
        Ownership(lsof: "p9369\nR56962\ncnode\nL\(NSUserName())\nn*:13000\n",
                  ps: "9369 56962 \(NSUserName()) node index.js\n", port: 13000, canTerminate: true),
        // someone else's (root's) nginx → no terminate button
        Ownership(lsof: "p80\nR1\ncnginx\nLroot\nn*:80\n",
                  ps: "80 1 root nginx: master process\n", port: 80, canTerminate: false),
    ])
    func terminationFollowsOwnership(_ c: Ownership) async throws {
        let m = model(["lsof": .ok(c.lsof), "ps -axo": .ok(c.ps)])
        await m.look(port: c.port)
        let entry = try #require(m.report?.entries.first)
        #expect(entry.canTerminate == c.canTerminate)
    }

    struct Ownership: Sendable, CustomTestStringConvertible {
        let lsof: String
        let ps: String
        let port: Int
        let canTerminate: Bool
        var testDescription: String { "port \(port) canTerminate=\(canTerminate)" }
    }

    // parsesManualShortcut moved to PaneShortcutTests.swift (M3): it has zero dependency on the port machinery,
    // only calls PaneShortcut.parse, and is the same concern as the similar parsing tests in that file.

    @Test("same user, command name still contains node, but lstart changed between two probes → refuses to send the signal")
    func refusesToKillWhenStartedAtChangesDespiteMatchingCommand() async throws {
        let terminator = RecordingTerminator()
        let runner = SequencedLstartRunner(
            fixed: [
                "lsof": .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
                "ps -axo": .ok("9369 1 \(NSUserName()) node index.js\n"),
            ],
            // look() gets the first value, and the terminate() recheck gets the second —
            // exactly the scenario "restart the dev server → pid reused → command line still contains node".
            lstartValues: ["Mon Jan  1 10:00:00 2024", "Mon Jan  1 11:00:00 2024"])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: terminator, panes: { [:] }, sessionNames: { [:] })
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        #expect(entry.startedAt == "Mon Jan  1 10:00:00 2024")
        let message = await m.terminate(entry, force: false)
        #expect(terminator.signals.isEmpty)
        #expect(message.contains("no longer the same process"))
    }

    /// C1: it is right that `.unknown` and `.doesNotMatch` collapse into the same answer on "whether to send the signal",
    /// but **the receipt must not collapse with them** — the receipt answers "what just happened".
    ///
    /// In the scenario this test builds, `ps -axo` returns **the same** `node index.js` throughout:
    /// the process really is still the original one, only the second `lstart` probe timed out. This test used to
    /// assert `message.contains("no longer the same process")`, i.e. **a green test was demanding that the program tell
    /// the user a definite falsehood** (and the user would judge "I can ignore this pid" by it).
    @Test("when the start-time probe times out on recheck (cannot get it) → fail-closed, refuse to send the signal, and the receipt must not say 'no longer'")
    func refusesToKillWhenRecheckStartedAtProbeTimesOut() async throws {
        let terminator = RecordingTerminator()
        let runner = SequencedLstartRunner(
            fixed: [
                "lsof": .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
                "ps -axo": .ok("9369 1 \(NSUserName()) node index.js\n"),
            ],
            lstartValues: ["Mon Jan  1 10:00:00 2024", nil])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: terminator, panes: { [:] }, sessionNames: { [:] })
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        #expect(entry.startedAt != nil)
        let message = await m.terminate(entry, force: false)
        #expect(terminator.signals.isEmpty, "when unsure, do not send — this half is unchanged")
        #expect(message.contains("Couldn't confirm"),
                "when the probe failed the receipt must say 'could not confirm', and must not assert in the code's place something it does not know")
        #expect(!message.contains("no longer the same process"),
                "the process is actually still the original one, saying 'no longer' is a definite falsehood")
    }

    /// The whole process tree could not be fetched on recheck (not `lstart` timing out alone): likewise `.unknown`,
    /// refuse to send the signal, and the receipt likewise must not assert "no longer".
    @Test("when the process tree cannot be fetched on recheck → refuse to send the signal, the receipt says 'could not confirm' rather than 'no longer'", arguments: [
        // The second path of C1: `processTree()` returns `nil` on timeout.
        SequencedProcessTreeRunner.ProbeResult.timedOut,
        // The second guard of `checkIdentity`: the probe ran successfully (exitCode 0, with output), but not a single
        // line could be parsed — more like "the output format is not recognized", not "there is not a single process". Since `processTree()`
        // got its `nil`, this guard has retreated to a fallback and the `nil` cases cannot cover it,
        // so it gets its own group of parameters.
        .found("<<< ps: unexpected output format >>>"),
    ])
    func refusesToKillWhenRecheckProcessTreeIsUnknown(
        _ recheck: SequencedProcessTreeRunner.ProbeResult
    ) async throws {
        let terminator = RecordingTerminator()
        let runner = SequencedProcessTreeRunner(
            lsof: .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
            psValues: [
                .found("9369 1 \(NSUserName()) node index.js"),  // look()
                recheck,                                          // the recheck of terminate
            ])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: terminator, panes: { [:] }, sessionNames: { [:] })
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        let message = await m.terminate(entry, force: false)
        #expect(terminator.signals.isEmpty)
        #expect(message.contains("Couldn't confirm"))
        #expect(!message.contains("no longer the same process"))
    }

    /// Counter anchor: "no longer" on the `.doesNotMatch` path is **true**, and must not be changed in passing by the fix above.
    /// Here the pid was reused by another process (the command name went from node to python).
    @Test("when the pid is really reused, the receipt still says 'no longer' — on this path that sentence is true")
    func confirmedMismatchStillSaysNotTheSameProcess() async throws {
        let terminator = RecordingTerminator()
        let runner = SequencedProcessTreeRunner(
            lsof: .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
            psValues: [
                .found("9369 1 \(NSUserName()) node index.js"),
                .found("9369 1 \(NSUserName()) python other.py"),
            ])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: terminator, panes: { [:] }, sessionNames: { [:] })
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        let message = await m.terminate(entry, force: false)
        #expect(terminator.signals.isEmpty)
        #expect(message.contains("no longer the same process"))
        #expect(!message.contains("Couldn't confirm"))
    }

    /// SIGKILL escalation: poll until the recheck finishes, with a generous budget — the delay is already injected at the millisecond level,
    /// without really waiting 3 seconds (precedent: `AppModelWindowTests.noticeClearsAfterDuration`).
    private func waitForForceKillRecheck(_ m: PortForensicsModel) async throws
        -> PortForensicsModel.ForceKillRecheck? {
        for _ in 0..<50 {
            if let recheck = m.forceKillRecheck { return recheck }
            try await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    /// The `(Int32, Int32)` tuple itself supports `==`, but `[(Int32, Int32)]` as a whole does not satisfy
    /// the `Equatable` constraint of `Array` (a tuple cannot declare protocol conformance); converting to strings for comparison
    /// sidesteps this, and the assertion has the same effect as comparing the arrays directly.
    private func signalDescriptions(_ signals: [(Int32, Int32)]) -> [String] {
        signals.map { "\($0.0):\($0.1)" }
    }

    @Test("after SIGTERM the recheck finds the process has exited → no force-kill entry appears, the text updates to exited")
    func recheckFindsProcessExited() async throws {
        let terminator = RecordingTerminator()
        let runner = SequencedProcessTreeRunner(
            lsof: .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
            psValues: [
                .found("9369 1 \(NSUserName()) node index.js"),  // look()
                .found("9369 1 \(NSUserName()) node index.js"),  // the recheck of terminate(force:false)
                .notFound,                                        // automatic recheck: not found, judged exited
            ])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: terminator, panes: { [:] }, sessionNames: { [:] },
                                   forceKillRecheckDelay: .milliseconds(10))
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        let message = await m.terminate(entry, force: false)
        #expect(message == "Sent SIGTERM")

        let recheck = try #require(await waitForForceKillRecheck(m), "waited 500ms, the recheck has not finished")
        #expect(recheck.pid == 9369)
        #expect(recheck.outcome == .exited, "the recheck should find that the process is already gone")
        #expect(signalDescriptions(terminator.signals) == signalDescriptions([(9369, SIGTERM)]),
                "no extra signal should appear")
    }

    @Test("going through force-kill → the terminator records signal 9, not 15")
    func forceKillSendsSignal9() async throws {
        let terminator = RecordingTerminator()
        let psLine = SequencedProcessTreeRunner.ProbeResult.found("9369 1 \(NSUserName()) node index.js")
        let runner = SequencedProcessTreeRunner(
            lsof: .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
            psValues: [psLine, psLine, psLine])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: terminator, panes: { [:] }, sessionNames: { [:] },
                                   forceKillRecheckDelay: .milliseconds(10))
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        _ = await m.terminate(entry, force: false)
        _ = try #require(await waitForForceKillRecheck(m), "waited 500ms, the recheck has not finished")

        let message = await m.terminate(entry, force: true)
        #expect(message == "Sent SIGKILL")
        #expect(signalDescriptions(terminator.signals)
                == signalDescriptions([(9369, SIGTERM), (9369, SIGKILL)]))
        #expect(m.forceKillRecheck == nil, "after the force-kill path finishes no entry should be offered again")
    }

    /// Review A: `scheduleForceKillRecheck` must clear the previous round's `forceKillRecheck` at the start,
    /// otherwise when the user clicks "Kill Process" again, for the few seconds before the new round's recheck finishes the UI would
    /// state an old conclusion that it no longer knows is still true.
    @Test("sending SIGTERM again clears the previous round's recheck conclusion, leaving no stale window")
    func terminateAgainClearsStaleRecheck() async throws {
        let terminator = RecordingTerminator()
        let psLine = SequencedProcessTreeRunner.ProbeResult.found("9369 1 \(NSUserName()) node index.js")
        let runner = SequencedProcessTreeRunner(
            lsof: .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
            psValues: [psLine, psLine, psLine, psLine])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: terminator, panes: { [:] }, sessionNames: { [:] },
                                   forceKillRecheckDelay: .milliseconds(10))
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        _ = await m.terminate(entry, force: false)
        let firstRecheck = try #require(await waitForForceKillRecheck(m), "waited 500ms, the recheck has not finished")
        #expect(firstRecheck.outcome == .stillRunning)

        // The user clicked "Kill Process" again — that SIGKILL button is still on the UI at this moment.
        _ = await m.terminate(entry, force: false)
        #expect(m.forceKillRecheck == nil,
                "the new round of SIGTERM should clear the previous round's recheck conclusion at once, leaving no stale window pointing at an old conclusion")
    }

    /// Review B: a probe timeout must not be played as "exited" — this is the mirror reproduction, on the escalation path, of this feature's core discipline
    /// of "do not play a timeout as 'nobody occupies it'". The process is actually alive and well, only the automatic recheck's
    /// `ps -axo` timed out, and `checkIdentity` must report `.unknown`, not
    /// `.exited` (which would make the user think the port is empty, walk away, while the service still holds it).
    @Test("the recheck probe times out (the process is actually still alive) → state unknown, does not say exited, and gives no force-kill button")
    func recheckReportsUnknownWhenProbeTimesOut() async throws {
        let terminator = RecordingTerminator()
        let psLine = SequencedProcessTreeRunner.ProbeResult.found("9369 1 \(NSUserName()) node index.js")
        let runner = SequencedProcessTreeRunner(
            lsof: .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
            psValues: [psLine, psLine, .timedOut])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: terminator, panes: { [:] }, sessionNames: { [:] },
                                   forceKillRecheckDelay: .milliseconds(10))
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        _ = await m.terminate(entry, force: false)

        let recheck = try #require(await waitForForceKillRecheck(m), "waited 500ms, the recheck has not finished")
        #expect(recheck.outcome == .unknown, "a probe timeout must not be taken as exited")
        #expect(terminator.signals.count == 1, "no extra signal should be sent because the state is unclear")
    }

    /// Separately pins down heuristic 2 in `checkIdentity` ("pid confirmed to exist, but this time `lstart`
    /// cannot be obtained alone" → `.unknown`), which must not be covered in passing by the test above of "the whole process tree cannot be found"
    /// (heuristic 1) — the `lstart` of `SequencedProcessTreeRunner`
    /// is fixed to `.empty`, `entry.startedAt` is `nil` from the start, and the condition `entry.startedAt != nil` of
    /// heuristic 2 can never hold in those tests. Here `SequencedLstartRunner` is used instead:
    /// `ps -axo` is fixed (this pid is present throughout), and only `lstart` changes in call order — look() gets the real value,
    /// the recheck of terminate(force:false) also gets the real value (letting SIGTERM go), and only the automatic recheck
    /// times out this once, alone.
    @Test("for a pid confirmed to exist, when lstart alone times out on recheck → state unknown, neither exited nor falling back to still running")
    func recheckReportsUnknownWhenOnlyLstartTimesOut() async throws {
        let terminator = RecordingTerminator()
        let runner = SequencedLstartRunner(
            fixed: [
                "lsof": .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
                "ps -axo": .ok("9369 1 \(NSUserName()) node index.js\n"),
            ],
            lstartValues: ["Mon Jan  1 10:00:00 2024", "Mon Jan  1 10:00:00 2024", nil])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: terminator, panes: { [:] }, sessionNames: { [:] },
                                   forceKillRecheckDelay: .milliseconds(10))
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        #expect(entry.startedAt != nil, "precondition: lstart was collected at the start")
        _ = await m.terminate(entry, force: false)

        let recheck = try #require(await waitForForceKillRecheck(m), "waited 500ms, the recheck has not finished")
        #expect(recheck.outcome == .unknown,
                "the pid is confirmed still there and the command name matches, but lstart alone timed out this time: it must not say exited, nor fall back to still running by the command name")
        #expect(terminator.signals.count == 1, "no extra signal should be sent because the state is unclear")
    }

    /// This round's load-bearing test: the window between SIGTERM and force-kill is exactly when a pid is most easily reused —
    /// the process has just died and the pid is immediately recycled to someone else. Force-kill must go through the full
    /// `KillGuard` recheck again, and must not trust the single fact "the pid can still be found".
    @Test("after SIGTERM the pid is reused (lstart changed) → refuse to send SIGKILL, only that one SIGTERM is recorded")
    func forceKillRefusesWhenPIDRecycledAfterSIGTERM() async throws {
        let terminator = RecordingTerminator()
        let runner = SequencedLstartRunner(
            fixed: [
                "lsof": .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
                "ps -axo": .ok("9369 1 \(NSUserName()) node index.js\n"),
            ],
            // look() gets the 1st value; the recheck of terminate(force:false) gets the 2nd
            // (not changed yet, letting SIGTERM go); force-kill's own recheck gets the 3rd
            // (changed — the pid was reused), and it must refuse to send.
            lstartValues: ["Mon Jan  1 10:00:00 2024", "Mon Jan  1 10:00:00 2024",
                          "Mon Jan  1 11:00:00 2024"])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: terminator, panes: { [:] }, sessionNames: { [:] })
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        let sigtermMessage = await m.terminate(entry, force: false)
        #expect(sigtermMessage == "Sent SIGTERM")
        #expect(signalDescriptions(terminator.signals) == signalDescriptions([(9369, SIGTERM)]))

        let sigkillMessage = await m.terminate(entry, force: true)
        #expect(sigkillMessage.contains("no longer the same process"))
        #expect(signalDescriptions(terminator.signals) == signalDescriptions([(9369, SIGTERM)]),
                "there must not be an extra SIGKILL — the pid is already another process")
    }

    // MARK: - I1: process tree could not be fetched ≠ not under any pane

    /// The chain (before the fix): `ps` times out → `processTree()` returns `[:]` → `chain` is `[]`
    /// → `PortAttributor.attribute(chain: [])` falls into `.unattributed` → the panel prints
    /// "Not under any pane (may have been daemonized)". A definite conclusion, while the code only knew
    /// "I failed to get it". The ledger recorded it as minor on the grounds that "it is fail-closed for KillGuard
    /// (safe)" — but `look()` is a **display** path, where fail-closed buys no correct statement.
    @Test("when the process tree probe times out at look() → attribution unknown, must not be said as 'not under any pane'")
    func processTreeTimeoutDoesNotClaimUnattributed() async throws {
        let runner = SequencedProcessTreeRunner(
            lsof: .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
            psValues: [.timedOut])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: RecordingTerminator(),
                                   panes: { [:] }, sessionNames: { [:] })
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        #expect(entry.attribution == .attributionUnavailable,
                "a probe that failed must not be disguised as .unattributed — the latter means 'the probe succeeded, and no known pane is on the chain'")
        #expect(entry.chain.isEmpty)
        #expect(entry.commandLine == nil)
    }

    /// The other half: `.unattributed` is true **on its own path** and must stay as a separate branch.
    /// Here the process tree was fetched, and the parent chain reached `launchd` without touching any known pane.
    @Test("process tree obtained, parent chain breaks at launchd → still .unattributed, must not be merged into 'unknown'")
    func daemonisedProcessStaysUnattributed() async throws {
        let runner = SequencedProcessTreeRunner(
            lsof: .ok("p700\nR1\ncmyserver\nL\(NSUserName())\nn*:13000\n"),
            psValues: [.found("700 1 \(NSUserName()) /usr/local/bin/myserver")])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: RecordingTerminator(),
                                   panes: { [:] }, sessionNames: { [:] })
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        #expect(entry.attribution == .unattributed)
        #expect(!entry.chain.isEmpty, "the parent chain really finished walking, not coming back empty-handed")
    }

    // MARK: - I2: Docker forwarding processes are never offered kill

    /// `com.docker.backend` runs as the current user and `canTerminate` is true — the UI used to
    /// look only at `attribution`, so `.dockerButUnreachable` fell into the `else` branch and got
    /// the whole set "Kill Process / Fill in kill / Copy PID". But the type docs of `DockerOutput`
    /// say it plainly: **killing Docker's forwarding process is wrong**. The fact ("this is a docker proxy")
    /// the model knew long ago, it just never made it into `Entry`.
    enum DockerAnswer: Sendable {
        /// Do not give "docker" in responses: FakeRunner's fallback is exitCode 1 →
        /// PortInspector.docker() judges .dockerButUnreachable, which is exactly the **constant** result
        /// M4 produces on machines like Homebrew/colima.
        case unreachable
        /// exitCode 0 + empty output = "asked, there is none" → .notDocker, attribution left untouched.
        case noContainer
    }

    @Test("whatever docker answers, a docker proxy process always has isDockerProxy marked on its Entry",
          arguments: [DockerAnswer.unreachable, .noContainer])
    func dockerProxyIsFlagged(_ answer: DockerAnswer) async throws {
        var responses: [String: RunResult] = [
            "lsof": .ok("p600\nR1\nccom.docker.backend\nL\(NSUserName())\nn*:13000\n"),
            "ps -axo": .ok("600 1 \(NSUserName()) com.docker.backend\n"),
        ]
        if answer == .noContainer {
            responses["docker"] = RunResult(stdout: "", stderr: "", exitCode: 0, timedOut: false)
        }
        let m = model(responses)
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        #expect(entry.isDockerProxy, "the UI relies on this flag to decide not to give a kill button, it cannot look only at attribution")
        switch answer {
        case .unreachable:
            #expect(entry.canTerminate, "precondition: same user, so without the flag a kill button would really grow")
            guard case .dockerUnreachable = entry.attribution else {
                Issue.record("precondition: the attribution on this path is not .docker"); return
            }
        case .noContainer:
            #expect(entry.attribution == .unattributed, "precondition: .notDocker does not change attribution")
        }
    }

    @Test("an ordinary process is not mislabeled as a docker proxy")
    func ordinaryListenerIsNotFlaggedAsDockerProxy() async throws {
        let m = model([
            "lsof": .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
            "ps -axo": .ok("9369 1 \(NSUserName()) node index.js\n"),
        ])
        await m.look(port: 13000)
        #expect(m.report?.entries.first?.isDockerProxy == false)
    }

    // MARK: - I3: the command-name fallback must be visible

    /// When `capturedStartedAt == nil`, `KillGuard` **does not look at the current side**,
    /// and falls straight back to pid/user/command-name substring matching — that is, this feature's most central line of defense
    /// (restart dev server → pid reuse → command line still contains node) is degraded at this moment.
    /// Keeping the fallback was a ruling, but the degradation must be spoken out loud, and the UI shows it at the inline confirmation step.
    @Test("no start time collected at look() → the Entry marks the recheck as degraded")
    func missingStartedAtMarksIdentityCheckDegraded() async throws {
        // The lstart of SequencedProcessTreeRunner defaults to .empty (finished, no output),
        // equivalent to that one `ps -o lstart=` hiccuping in production.
        let runner = SequencedProcessTreeRunner(
            lsof: .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
            psValues: [.found("9369 1 \(NSUserName()) node index.js")])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: RecordingTerminator(),
                                   panes: { [:] }, sessionNames: { [:] })
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        #expect(entry.startedAt == nil, "precondition: the start time was not collected this time")
        #expect(entry.identityCheckIsDegraded,
                "without a start time only the command name can be compared, and the user must see this sentence before pressing confirm")
    }

    @Test("start time collected → the recheck is not degraded, no needless scaring of the user")
    func capturedStartedAtIsNotDegraded() async throws {
        let runner = SequencedLstartRunner(
            fixed: [
                "lsof": .ok("p9369\nR1\ncnode\nL\(NSUserName())\nn*:13000\n"),
                "ps -axo": .ok("9369 1 \(NSUserName()) node index.js\n"),
            ],
            lstartValues: ["Mon Jan  1 10:00:00 2024"])
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: RecordingTerminator(),
                                   panes: { [:] }, sessionNames: { [:] })
        await m.look(port: 13000)
        let entry = try #require(m.report?.entries.first)
        #expect(!entry.identityCheckIsDegraded)
    }

    @Test("forget(pane:) clears the cooldown too — after forgetting, the same error can be reported again at once")
    func forgetClearsCooldownToo() {
        let m = model([:])
        let bytes = Array("listen EADDRINUSE: address already in use 0.0.0.0:13000\n".utf8)
        m.observe(pane: "%0", bytes: bytes)
        #expect(m.banner?.port == 13000)
        m.dismissBanner()
        m.forget(pane: "%0")
        m.observe(pane: "%0", bytes: bytes)
        #expect(m.banner?.port == 13000, "the cooldown should be cleared after forget, it must not still be within the window")
    }

    @Test("panePIDIndex filters out the sentinel panePID == 0, two 0s do not collide on the key")
    func panePIDIndexFiltersSentinelZero() {
        let session = IMuxSession()
        session.model.apply(TmuxSnapshot(
            sessions: [TmuxSessionInfo(sessionID: "$0", name: "s", attachedClients: 0, activity: 0)],
            windows: [TmuxWindowInfo(sessionID: "$0", windowID: "@0", index: 0, name: "w",
                                     isActive: true, layout: "x")],
            panes: [
                testPane(id: "%0", panePID: 0),
                testPane(id: "%1", panePID: 0),
                testPane(id: "%2", panePID: 4242),
            ]))
        let index = session.panePIDIndex()
        #expect(index.count == 1)
        #expect(index[0] == nil, "the sentinel pid 0 must not enter the index, otherwise two unknown panes would collide on the same key")
        #expect(index[4242]?.paneID == "%2")
    }

    /// `left`/`right` have default values: `panePIDIndexFiltersSentinelZero` does not care about geometry,
    /// only tests that need a real grid (`syncGroup`/`paneGroup.focus`) pass different rectangles,
    /// avoiding two panes of the same window overlapping in the same place.
    private func testPane(id: String, panePID: Int32 = 0, isActive: Bool = false,
                          left: Int = 0, right: Int = 79) -> TmuxPaneInfo {
        TmuxPaneInfo(sessionID: "$0", windowID: "@0", paneID: id, index: 0, isActive: isActive,
                    width: 80, height: 24, currentPath: "/tmp", currentCommand: "zsh", title: "",
                    cursorX: 0, cursorY: 0, alternateOn: false, wrap: true, cursorVisible: true,
                    insertMode: false, applicationCursorKeys: false, applicationKeypad: false,
                    originMode: false, scrollRegion: 0...23, savedCursorX: nil, savedCursorY: nil,
                    mouseMode: .off, mouseSGR: false, left: left, top: 0, right: right, bottom: 23,
                    panePID: panePID)
    }

    /// One session + one window (`@0`) + the given set of panes. After `model.apply`
    /// `syncGroup(windowID:)` can fill in the `paneGroup` geometry with zero tmux connections —
    /// `panePIDIndexFiltersSentinelZero` already uses the same technique (that test does not need
    /// a real grid, so it does not call `syncGroup`; this one does).
    private func snapshot(panes: [TmuxPaneInfo]) -> TmuxSnapshot {
        TmuxSnapshot(
            sessions: [TmuxSessionInfo(sessionID: "$0", name: "s", attachedClients: 0, activity: 0)],
            windows: [TmuxWindowInfo(sessionID: "$0", windowID: "@0", index: 0, name: "w",
                                     isActive: true, layout: "x")],
            panes: panes)
    }

    @Test("when a pane disappears from the group syncGroup forgets it (no real tmux connection needed)")
    func syncGroupForgetsRemovedPane() {
        let session = IMuxSession()
        let err = Array("listen EADDRINUSE: address already in use 0.0.0.0:13000\n".utf8)
        session.model.apply(snapshot(panes: [
            testPane(id: "%0", isActive: true, left: 0, right: 39),
            testPane(id: "%1", left: 40, right: 79),
        ]))
        session.syncGroup(windowID: "@0")
        session.ports.observe(pane: "%1", bytes: err)
        #expect(session.ports.banner?.port == 13000)
        session.ports.dismissBanner()

        // %1 leaves the group: only %0 is left.
        session.model.apply(snapshot(panes: [testPane(id: "%0", isActive: true, left: 0, right: 79)]))
        session.syncGroup(windowID: "@0")   // → change.removed should contain %1

        session.ports.observe(pane: "%1", bytes: err)
        #expect(session.ports.banner?.port == 13000,
                "syncGroup did not forget the pane that left the group, the cooldown suppressed this error")
    }

    /// `performJump`, the core split out of `jump(to:in:)`, can be awaited directly — no need to guess
    /// when a fire-and-forget `Task` finishes. The window is a real `NSWindow` built offscreen
    /// (same technique as `PaneFocusTests`), and `TerminalFocus.focus` does not need a key window.
    @Test("performJump hands both the logical focus and the keyboard focus to the target pane (no real tmux connection needed)")
    func performJumpMovesFocusToTargetPane() async throws {
        let session = IMuxSession()
        session.model.apply(snapshot(panes: [
            testPane(id: "%0", isActive: true, left: 0, right: 39),
            testPane(id: "%1", left: 40, right: 79),
        ]))
        session.model.select(windowID: "@0")
        // Make select(windowID:) hit the idempotence guard and return directly — no real client needed.
        session.visibleEpisodeWindowID = "@0"
        session.syncGroup(windowID: "@0")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var options = TerminalOptions.default
        options.cols = 40; options.rows = 20
        let left = FocusClaimingTerminalView(
            frame: CGRect(x: 0, y: 0, width: 400, height: 400), font: nil, options: options)
        left.paneID = "%0"
        let right = FocusClaimingTerminalView(
            frame: CGRect(x: 400, y: 0, width: 400, height: 400), font: nil, options: options)
        right.paneID = "%1"
        window.contentView?.addSubview(left)
        window.contentView?.addSubview(right)
        window.makeFirstResponder(left)
        try #require(window.firstResponder === left, "precondition does not hold")

        await session.performJump(windowID: "@0", paneID: "%1", in: window)

        #expect(session.paneGroup.focusedPaneID == "%1", "the logical focus was not handed to the target pane")
        #expect(window.firstResponder === right, "the keyboard focus was not handed to the target pane's view")
    }
}

final class RecordingTerminator: ProcessTerminator, @unchecked Sendable {
    private(set) var signals: [(Int32, Int32)] = []
    func terminate(pid: Int32, signal: Int32) -> Bool {
        signals.append((pid, signal)); return true
    }
}
