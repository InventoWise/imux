import Foundation
import Testing
@testable import CommandBook

/// Entries just launched that the scan hasn't recognized yet (`RecentLaunches`), and "stopping" doesn't count as running (`activeRuns`).
@Suite("Criteria for duplicate launches")
struct RecentLaunchesTests {
    let now = Date(timeIntervalSince1970: 1_789_900_000)
    let shell = RunIdentity(pid: 1, startedAtSeconds: 1)

    private func document(running id: UUID? = nil, startedAt: Date? = nil, missedScans: Int = 0) -> CommandBookDocument {
        var doc = CommandBookDocument()
        if let id, let startedAt {
            var record = RunRecord(entryID: id, run: RunIdentity(pid: 9, startedAt: startedAt), shell: shell,
                                   origin: .tmux(session: "s", window: "w"))
            record.missedScans = missedScans
            doc.running.runs = [record]
        }
        return doc
    }

    @Test("Within 15 seconds of launch counts as just launched; after that it doesn't")
    func window() {
        let id = UUID()
        var recent = RecentLaunches()
        recent.note([id], at: now)
        #expect(recent.pending(in: document(), now: now.addingTimeInterval(9)) == [id])
        #expect(recent.pending(in: document(), now: now.addingTimeInterval(15)).isEmpty)
    }

    @Test("The scan recognized a run after this launch: handed to running, no longer counts as just launched")
    func seenByScan() {
        let id = UUID()
        var recent = RecentLaunches()
        recent.note([id], at: now)
        let observed = document(running: id, startedAt: now.addingTimeInterval(-1))
        #expect(recent.pending(in: observed, now: now.addingTimeInterval(5)).isEmpty)
        // // An earlier run (one that existed before the launch) doesn't count as having recognized this one
        let older = document(running: id, startedAt: now.addingTimeInterval(-60))
        #expect(recent.pending(in: older, now: now.addingTimeInterval(5)) == [id])
    }

    @Test("Stopping (process gone, waiting for the second round of confirmation) doesn't count as running: same for project launch, directory rows and restart offer")
    func stoppingIsNotRunning() throws {
        var doc = CommandBookDocument()
        let id = doc.addManual(command: "pnpm dev", cwd: "/p", title: nil, now: now)
        var record = RunRecord(entryID: id, run: RunIdentity(pid: 9, startedAt: now), shell: shell,
                               origin: .tmux(session: "s", window: "w"))
        record.missedScans = 1
        doc.running.runs = [record]
        #expect(doc.running.activeEntryIDs.isEmpty)
        let entry = try #require(doc.entry(id: id))
        #expect(CommandCatalog.status(of: entry, in: doc) == .idle)
        let project = doc.addProject(name: "全套", items: [ProjectItem(entryID: id, session: nil, window: nil)], now: now)
        #expect(try #require(doc.launchOffer(for: project)).running.isEmpty)
    }

    @Test("The restart offer drops the just-launched")
    func restartOfferExcludesPending() throws {
        var doc = CommandBookDocument()
        let id = doc.addManual(command: "pnpm dev", cwd: "/p", title: nil, now: now)
        var lost = RunRecord(entryID: id, run: RunIdentity(pid: 9, startedAt: now), shell: shell,
                             origin: .tmux(session: "s", window: "w"))
        lost.lostAt = now
        lost.lostReason = .tmux
        doc.running.lost = [lost]
        #expect(RestartOffer.make(from: doc, now: now) != nil)
        #expect(RestartOffer.make(from: doc, now: now, excluding: [id]) == nil)
    }
}
