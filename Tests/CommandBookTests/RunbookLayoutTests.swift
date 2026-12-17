import Foundation
import Testing
@testable import CommandBook

@Suite("Runbook scopes: projects, frequent, all, search, sort")
struct RunbookLayoutTests {
    let t0 = Date(timeIntervalSince1970: 1_789_900_000)
    let home = "/Users/u"

    private func entry(_ command: String, cwd: String, runs: Int = 1, age: TimeInterval = 0,
                       origin: EntryOrigin = .external(terminal: nil)) -> CommandEntry {
        CommandEntry(id: UUID(), command: command, cwd: cwd, observed: ObservedKey(command: command, cwd: cwd),
                     origin: origin, needsCompletion: false, firstSeenAt: t0, lastSeenAt: t0.addingTimeInterval(-age),
                     runCount: runs, lastRun: nil)
    }

    private func running(_ id: UUID) -> RunRecord {
        RunRecord(entryID: id, run: RunIdentity(pid: 3, startedAt: t0), shell: RunIdentity(pid: 2, startedAt: t0),
                  origin: .tmux(session: "s", window: "w"))
    }

    @Test("Projects: in the order the user created them; within a group by edit order; hidden ones don't appear; one entry may be in two projects")
    func projects() {
        let api = entry("pnpm dev", cwd: "/p/api", runs: 5)
        let ngrok = entry("ngrok http 3000", cwd: "/p/api", runs: 3)
        let hiddenOne = entry("pnpm test", cwd: "/p/api", runs: 9)
        var doc = CommandBookDocument(entries: [api, ngrok, hiddenOne], hidden: [hiddenOne.id])
        doc.addProject(name: "全套", items: [ngrok, hiddenOne, api].map { ProjectItem(entryID: $0.id, session: nil, window: nil) }, now: t0)
        doc.addProject(name: "隧道", items: [ProjectItem(entryID: ngrok.id, session: nil, window: nil)], now: t0)
        let groups = RunbookLayout.projects(doc, home: home)
        #expect(groups.map(\.title) == ["全套", "隧道"])
        #expect(groups[0].rows.map(\.id) == [ngrok.id, api.id])
        #expect(groups[1].rows.map(\.id) == [ngrok.id])
        #expect(groups[0].id != groups[1].id)
    }

    @Test("Frequent: pinned / ≥2 runs / manual / running; pinned first in pin order, the rest most recent first; those run only once are only in All")
    func frequent() {
        let pinnedB = entry("make serve", cwd: "/p/web", age: 500)
        let pinnedA = entry("make docs", cwd: "/p/web", age: 600)
        let twice = entry("pnpm dev", cwd: "/p/web", runs: 2, age: 30)
        let live = entry("ssh box", cwd: home, age: 1)
        let manual = entry("./deploy.sh", cwd: "/p/web", age: 20, origin: .manual)
        let once = entry("ssh old", cwd: home, age: 5)
        var doc = CommandBookDocument(entries: [pinnedB, pinnedA, twice, live, manual, once], pinned: [pinnedA.id, pinnedB.id])
        doc.running.runs = [running(live.id)]
        #expect(RunbookLayout.frequent(doc, home: home).map(\.id) == [pinnedA.id, pinnedB.id, live.id, manual.id, twice.id])
        #expect(RunbookLayout.all(doc, home: home).map(\.id) == [live.id, once.id, manual.id, twice.id, pinnedB.id, pinnedA.id],
                "All: most recently seen first, including one-offs")
    }

    @Test("Running count and launchable count")
    func counts() {
        let a = entry("a", cwd: "/p", runs: 2), b = entry("b", cwd: "/p", runs: 2)
        var doc = CommandBookDocument(entries: [a, b])
        doc.addProject(name: "g", items: [a, b].map { ProjectItem(entryID: $0.id, session: nil, window: nil) }, now: t0)
        doc.running.runs = [running(a.id)]
        let group = RunbookLayout.projects(doc, home: home)[0]
        #expect(group.runningCount == 1 && group.idleCount == 1)
    }

    @Test("Search: ignores scope and searches everything; command matches rank before directory-name matches; a project-name match brings out the project's entries; display names count too; an empty query is nil")
    func search() {
        let dev = entry("pnpm dev", cwd: "/p/api")
        let inDir = entry("make", cwd: "/p/dev-tools")
        let goalOnly = entry("ngrok http 3000", cwd: "/p/x", age: 50)
        let hiddenOne = entry("pnpm dev --host", cwd: "/p/api")
        var doc = CommandBookDocument(entries: [inDir, dev, goalOnly, hiddenOne], hidden: [hiddenOne.id])
        doc.addProject(name: "Dev 全套", items: [ProjectItem(entryID: goalOnly.id, session: nil, window: nil)], now: t0)
        #expect(RunbookLayout.results(doc, query: " DEV ", home: home)?.rows.map(\.id) == [dev.id, inDir.id, goalOnly.id])
        #expect(RunbookLayout.results(doc, query: "zzz", home: home)?.rows.isEmpty == true)
        #expect(RunbookLayout.results(doc, query: "  ", home: home) == nil)
        let ssh = entry("ssh -i key.pem ec2-user@acme-portal", cwd: home)
        #expect(RunbookLayout.results(CommandBookDocument(entries: [ssh]), query: "ssh acme", home: home)?.rows.count == 1,
                "`ssh acme` appears contiguously only in the display name")
    }

    @Test("Sort: name / project / recent / count, both directions; ties keep the original order; nil as is")
    func sorting() {
        let a = entry("pnpm dev", cwd: "/p/web", runs: 3, age: 10)
        let b = entry("ngrok http 13000", cwd: "/p/api", runs: 9, age: 30)
        let c = entry("pnpm dev", cwd: "/p/api", runs: 3, age: 20)
        let rows = RunbookLayout.all(CommandBookDocument(entries: [a, b, c]), home: home)
        #expect(rows.map(\.id) == [a.id, c.id, b.id])
        #expect(RunbookLayout.sorted(rows, by: nil, ascending: false).map(\.id) == [a.id, c.id, b.id])
        #expect(RunbookLayout.sorted(rows, by: .name, ascending: true).map(\.id) == [b.id, a.id, c.id], "Same name keeps the original order")
        #expect(RunbookLayout.sorted(rows, by: .project, ascending: true).map(\.id) == [c.id, b.id, a.id])
        #expect(RunbookLayout.sorted(rows, by: .lastSeen, ascending: true).map(\.id) == [b.id, c.id, a.id])
        #expect(RunbookLayout.sorted(rows, by: .runs, ascending: false).map(\.id) == [b.id, a.id, c.id])
    }

    @Test("Remove from project: only that one, other projects untouched")
    func removeFromProject() {
        let a = entry("a", cwd: "/p")
        var doc = CommandBookDocument(entries: [a])
        let g1 = doc.addProject(name: "1", items: [ProjectItem(entryID: a.id, session: nil, window: nil)], now: t0)
        let g2 = doc.addProject(name: "2", items: [ProjectItem(entryID: a.id, session: nil, window: nil)], now: t0)
        doc.removeFromProject(g1, entryID: a.id, now: t0)
        #expect(doc.project(id: g1)?.items.isEmpty == true)
        #expect(doc.project(id: g2)?.items.count == 1)
    }
}
