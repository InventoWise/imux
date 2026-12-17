import Foundation
import Testing
@testable import CommandBook

@Suite("Merging duplicate entries")
struct CommandBookMergeTests {
    let t0 = Date(timeIntervalSince1970: 1_789_900_000)

    private func entry(_ command: String, cwd: String = "/p", origin: EntryOrigin, runCount: Int,
                       seen offset: TimeInterval, editedAt: Date? = nil,
                       title: String? = nil) -> CommandEntry {
        let at = t0.addingTimeInterval(offset)
        return CommandEntry(id: UUID(), command: command, cwd: cwd,
                            observed: ObservedKey(command: command, cwd: cwd), origin: origin,
                            needsCompletion: false, firstSeenAt: at, lastSeenAt: at, runCount: runCount,
                            lastRun: nil, title: title, editedAt: editedAt)
    }

    /// The shape hit in manual acceptance: the collector had collected one, the user then manually added an identical one, so the same command had two rows,
    /// and the pinned row (the manual one) never showed "running".
    @Test("Two entries with the same observation key merge into one: keeps the id that appeared first, run counts add up, pin and running state follow over")
    func mergesDuplicates() throws {
        let observed = entry("pnpm dev", origin: .tmux(session: "api", window: "pnpm dev"), runCount: 4, seen: 0)
        let manual = entry("pnpm dev", origin: .manual, runCount: 0, seen: 100,
                           editedAt: t0.addingTimeInterval(100), title: "接口")
        var doc = CommandBookDocument(entries: [observed, manual], pinned: [manual.id])
        doc.running.runs = [RunRecord(entryID: observed.id, run: RunIdentity(pid: 9, startedAt: t0),
                                      shell: RunIdentity(pid: 8, startedAt: t0), origin: observed.origin)]
        doc.projects = [CommandProject(id: UUID(), name: "全套",
                                       items: [ProjectItem(entryID: manual.id, session: nil, window: nil),
                                               ProjectItem(entryID: observed.id, session: "api", window: "w")],
                                       createdAt: t0, updatedAt: t0)]

        doc.autoBackup = SessionBackup(server: "1:1", sessions: [BackupSession(name: "api", path: "/p", windows: [
            BackupWindow(name: "a", cwd: "/p", commands: [manual.id]), BackupWindow(name: "b", cwd: "/p", commands: [observed.id]),
        ])])

        doc.mergeDuplicateEntries()

        #expect(doc.entries.map(\.id) == [observed.id])
        #expect(doc.autoBackup.sessions[0].windows.map(\.commands) == [[observed.id], []], "References in the auto backup are redirected, without duplicates")
        let kept = try #require(doc.entry(id: observed.id))
        #expect(kept.runCount == 4)
        #expect(kept.title == "接口", "The user-given name must be kept")
        #expect(doc.pinned == [observed.id], "Pin follows onto the kept one")
        #expect(doc.running.runs.map(\.entryID) == [observed.id])
        #expect(doc.projects.first?.items.map(\.entryID) == [observed.id], "The two items in the project merge into one")
    }

    @Test("When there are no duplicates nothing is touched")
    func leavesUniqueEntriesAlone() {
        let a = entry("pnpm dev", origin: .manual, runCount: 0, seen: 0)
        let b = entry("ngrok http 3000", origin: .manual, runCount: 0, seen: 0)
        var doc = CommandBookDocument(entries: [a, b], pinned: [b.id, a.id])
        let before = doc
        doc.mergeDuplicateEntries()
        #expect(doc == before)
    }

    @Test("Manually adding an already collected command: pins the existing one, creates no new one")
    func addManualReusesExistingEntry() throws {
        let observed = entry("pnpm dev", origin: .tmux(session: "api", window: "pnpm dev"), runCount: 4, seen: 0)
        var doc = CommandBookDocument(entries: [observed])
        let id = doc.addManual(command: "pnpm dev", cwd: "/p", title: "接口", now: t0.addingTimeInterval(50))
        #expect(id == observed.id)
        #expect(doc.entries.count == 1)
        #expect(doc.pinned == [observed.id])
        let kept = try #require(doc.entry(id: observed.id))
        #expect(kept.title == "接口")
        #expect(kept.runCount == 4, "Existing run records must not be wiped")
    }
}
