import Foundation
import Testing
@testable import CommandBook

@Suite("Merging observations and stop classification")
struct ObservationLedgerTests {
    let t0 = Date(timeIntervalSince1970: 2_000_000)
    let shell = RunIdentity(pid: 500, startedAtSeconds: 1_000_000)
    let key = ObservedKey(command: "pnpm dev", cwd: "/p/api")

    private func run(_ pid: Int32, startedAt: Date) -> RunIdentity {
        RunIdentity(pid: pid, startedAt: startedAt)
    }
    private func observe(_ run: RunIdentity, origin: EntryOrigin = .external(terminal: "Wave"),
                         key: ObservedKey? = nil) -> ScanObservation {
        ScanObservation(key: key ?? self.key, needsCompletion: false, origin: origin, run: run, shell: shell)
    }
    private func scan(_ observations: [ScanObservation], alive: Set<RunIdentity>, at now: Date,
                      _ doc: CommandBookDocument) -> CommandBookDocument {
        ObservationLedger.applyScan(observations, isAlive: alive.contains, now: now, to: doc)
    }

    @Test("A new command under 30 seconds: not collected, no run recorded")
    func youngNewCommandIsIgnored() {
        let r = run(10, startedAt: t0)
        let doc = scan([observe(r)], alive: [r, shell], at: t0.addingTimeInterval(29), CommandBookDocument())
        #expect(doc.entries.isEmpty)
        #expect(doc.running.runs.isEmpty)
    }

    @Test("At 30 seconds: creates an entry, records one run")
    func oldEnoughCommandIsAdmitted() throws {
        let r = run(10, startedAt: t0)
        let doc = scan([observe(r)], alive: [r, shell], at: t0.addingTimeInterval(30), CommandBookDocument())
        let entry = try #require(doc.entries.first)
        #expect(entry.command == "pnpm dev")
        #expect(entry.runCount == 1)
        #expect(doc.running.runs.map(\.run) == [r])
    }

    @Test("Two concurrent runs of the same entry: recorded as 2, and afterwards it doesn't grow each round")
    func concurrentRunsDoNotInflate() {
        let a = run(10, startedAt: t0), b = run(11, startedAt: t0)
        var doc = scan([observe(a), observe(b)], alive: [a, b, shell], at: t0.addingTimeInterval(60),
                       CommandBookDocument())
        #expect(doc.entries.first?.runCount == 2)
        for step in 1...5 {
            doc = scan([observe(a), observe(b)], alive: [a, b, shell],
                       at: t0.addingTimeInterval(60 + Double(step) * 10), doc)
        }
        #expect(doc.entries.first?.runCount == 2)
        #expect(doc.running.runs.count == 2)
    }

    @Test("A new run of an existing entry ignores the 30-second threshold: counts as running immediately")
    func knownEntryIgnoresAgeGate() {
        let old = run(10, startedAt: t0)
        var doc = scan([observe(old)], alive: [old, shell], at: t0.addingTimeInterval(60), CommandBookDocument())
        let fresh = run(20, startedAt: t0.addingTimeInterval(100))
        doc = scan([observe(fresh)], alive: [fresh, shell], at: t0.addingTimeInterval(101), doc)
        #expect(doc.running.runs.contains { $0.run == fresh })
        #expect(doc.entries.first?.runCount == 2)
    }

    @Test("Command gone, shell still there: removed only after two consecutive rounds, doesn't enter the lost list")
    func stoppedInShellIsDropped() {
        let r = run(10, startedAt: t0)
        var doc = scan([observe(r)], alive: [r, shell], at: t0.addingTimeInterval(60), CommandBookDocument())
        doc = scan([], alive: [shell], at: t0.addingTimeInterval(70), doc)
        #expect(doc.running.runs.first?.missedScans == 1)
        doc = scan([], alive: [shell], at: t0.addingTimeInterval(80), doc)
        #expect(doc.running.runs.isEmpty)
        #expect(doc.running.lost.isEmpty)
    }

    @Test("Command and shell both gone: enters the lost list, external sources recorded as terminal, tmux sources as tmux")
    func lostWithTerminal() {
        let a = run(10, startedAt: t0)
        let b = run(12, startedAt: t0)
        let other = ObservedKey(command: "ssh h", cwd: "/")
        var doc = scan([observe(a), observe(b, origin: .tmux(session: "s", window: "w"), key: other)],
                       alive: [a, b, shell], at: t0.addingTimeInterval(60), CommandBookDocument())
        doc = scan([], alive: [], at: t0.addingTimeInterval(70), doc)
        doc = scan([], alive: [], at: t0.addingTimeInterval(80), doc)
        #expect(Set(doc.running.lost.compactMap(\.lostReason)) == [.terminal, .tmux])
        #expect(doc.running.lost.allSatisfy { $0.lastSeenAt != nil && $0.lostAt != nil })
        #expect(doc.running.runs.isEmpty)
    }

    @Test("Alive but not observed this round (unattributable, blocked by a rule): doesn't count as absent")
    func aliveButUnobservedIsKept() {
        let r = run(10, startedAt: t0)
        var doc = scan([observe(r)], alive: [r, shell], at: t0.addingTimeInterval(60), CommandBookDocument())
        doc = scan([], alive: [r, shell], at: t0.addingTimeInterval(70), doc)
        doc = scan([], alive: [r, shell], at: t0.addingTimeInterval(80), doc)
        #expect(doc.running.runs.first?.missedScans == 0)
    }

    @Test("A lost entry runs again: the lost record is void")
    func runningAgainClearsLost() {
        let r = run(10, startedAt: t0)
        var doc = scan([observe(r)], alive: [r, shell], at: t0.addingTimeInterval(60), CommandBookDocument())
        doc = scan([], alive: [], at: t0.addingTimeInterval(70), doc)
        doc = scan([], alive: [], at: t0.addingTimeInterval(80), doc)
        #expect(doc.running.lost.count == 1)
        let again = run(30, startedAt: t0.addingTimeInterval(90))
        doc = scan([observe(again)], alive: [again, shell], at: t0.addingTimeInterval(91), doc)
        #expect(doc.running.lost.isEmpty)
    }

    @Test("lastScanAt is updated every round; updatedAt doesn't move when the running set is unchanged")
    func timestamps() {
        let r = run(10, startedAt: t0)
        var doc = scan([observe(r)], alive: [r, shell], at: t0.addingTimeInterval(60), CommandBookDocument())
        doc = scan([observe(r)], alive: [r, shell], at: t0.addingTimeInterval(70), doc)
        #expect(doc.running.lastScanAt == t0.addingTimeInterval(70))
        #expect(doc.running.updatedAt == t0.addingTimeInterval(60))
    }

    @Test("At startup: ones still alive are kept; those whose command is gone but shell remains are dropped; those fully gone enter the lost list")
    func startupSameBoot() {
        let alive = run(10, startedAt: t0), stopped = run(11, startedAt: t0), gone = run(12, startedAt: t0)
        let deadShell = RunIdentity(pid: 600, startedAtSeconds: 1_000_000)
        var doc = CommandBookDocument()
        let id = UUID()
        doc.running.bootTime = Date(timeIntervalSince1970: 1_000)
        doc.running.lastScanAt = t0
        doc.running.runs = [
            RunRecord(entryID: id, run: alive, shell: shell, origin: .external(terminal: nil)),
            RunRecord(entryID: UUID(), run: stopped, shell: shell, origin: .external(terminal: nil)),
            RunRecord(entryID: UUID(), run: gone, shell: deadShell, origin: .tmux(session: "s", window: "w")),
        ]
        let result = ObservationLedger.classifyOnStartup(
            isAlive: [alive, shell].contains, bootTime: Date(timeIntervalSince1970: 1_000),
            now: t0.addingTimeInterval(600), doc)
        #expect(result.running.runs.map(\.run) == [alive])
        #expect(result.running.lost.map(\.run) == [gone])
        #expect(result.running.lost.first?.lostReason == .tmux)
        #expect(result.running.lost.first?.lastSeenAt == t0)
        #expect(result.running.offlineGaps == [DateInterval(start: t0, end: t0.addingTimeInterval(600))])
    }

    @Test("At startup when the boot time changed: lost reason recorded as reboot, and the new boot time recorded")
    func startupAfterReboot() {
        let r = run(10, startedAt: t0)
        var doc = CommandBookDocument()
        doc.running.bootTime = Date(timeIntervalSince1970: 1_000)
        doc.running.runs = [RunRecord(entryID: UUID(), run: r, shell: shell, origin: .external(terminal: "Wave"))]
        let newBoot = Date(timeIntervalSince1970: 5_000)
        let result = ObservationLedger.classifyOnStartup(isAlive: { _ in false }, bootTime: newBoot,
                                                         now: t0, doc)
        #expect(result.running.lost.first?.lostReason == .reboot)
        #expect(result.running.bootTime == newBoot)
    }
}
