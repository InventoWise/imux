import Foundation
import Testing
@testable import CommandBook

@Suite("Projects: add, delete, edit, generate from running, turn into a launch list")
struct CommandBookProjectsTests {
    let t0 = Date(timeIntervalSince1970: 1_789_900_000)

    private func entry(_ command: String, origin: EntryOrigin) -> CommandEntry {
        CommandEntry(id: UUID(), command: command, cwd: "/p", observed: ObservedKey(command: command, cwd: "/p"),
                     origin: origin, needsCompletion: false, firstSeenAt: t0, lastSeenAt: t0, runCount: 1,
                     lastRun: nil)
    }

    private func run(_ entry: CommandEntry, startedAt offset: TimeInterval, origin: EntryOrigin) -> RunRecord {
        RunRecord(entryID: entry.id, run: RunIdentity(pid: Int32(100 + offset), startedAt: t0.addingTimeInterval(offset)),
                  shell: RunIdentity(pid: 1, startedAt: t0), origin: origin)
    }

    @Test("Entries put into a project: tmux sources return to the original session and window, the rest go into a shared new session")
    func projectItemFollowsOrigin() {
        let tmux = entry("pnpm dev", origin: .tmux(session: "api", window: "pnpm dev"))
        let wave = entry("ngrok http 3000", origin: .external(terminal: "Wave"))
        let doc = CommandBookDocument(entries: [tmux, wave])
        #expect(doc.projectItem(for: tmux.id) == ProjectItem(entryID: tmux.id, session: "api", window: "pnpm dev"))
        #expect(doc.projectItem(for: wave.id) == ProjectItem(entryID: wave.id, session: nil, window: nil))
        #expect(doc.projectItem(for: UUID()) == nil)
    }

    @Test("Save running as a project: in start order, one item per entry, hidden ones don't count")
    func runningItems() {
        let a = entry("a", origin: .tmux(session: "s", window: "a"))
        let b = entry("b", origin: .external(terminal: "Wave"))
        let c = entry("c", origin: .external(terminal: nil))
        var doc = CommandBookDocument(entries: [a, b, c], hidden: [c.id])
        doc.running.runs = [run(b, startedAt: 20, origin: b.origin), run(a, startedAt: 10, origin: a.origin),
                            run(a, startedAt: 30, origin: a.origin), run(c, startedAt: 5, origin: c.origin)]
        #expect(doc.runningProjectItems() == [ProjectItem(entryID: a.id, session: "s", window: "a"),
                                            ProjectItem(entryID: b.id, session: nil, window: nil)])
    }

    @Test("The default name doesn't duplicate existing ones; a blank name uses the default; a blank name on edit keeps the original")
    func names() throws {
        var doc = CommandBookDocument()
        #expect(doc.nextProjectName() == "Project 1")
        let first = doc.addProject(name: "  ", items: [], now: t0)
        #expect(doc.project(id: first)?.name == "Project 1")
        doc.addProject(name: "Project 2", items: [], now: t0)
        #expect(doc.nextProjectName() == "Project 3")
        doc.updateProject(id: first, name: " ", items: [], now: t0)
        #expect(doc.project(id: first)?.name == "Project 1")
        doc.updateProject(id: first, name: "全套", items: [], now: t0.addingTimeInterval(5))
        #expect(doc.project(id: first)?.name == "全套")
        #expect(doc.project(id: first)?.updatedAt == t0.addingTimeInterval(5))
    }

    @Test("Delete returns undo info; adding to a project doesn't duplicate")
    func deleteAndAdd() throws {
        let a = entry("a", origin: .manual)
        var doc = CommandBookDocument(entries: [a])
        let id = doc.addProject(name: "x", items: [], now: t0)
        doc.addToProject(id, entryID: a.id, now: t0)
        doc.addToProject(id, entryID: a.id, now: t0)
        #expect(doc.project(id: id)?.items.count == 1)
        let project = try #require(doc.project(id: id))
        #expect(doc.deleteProject(id) == .deleteProject(project, index: 0))
        #expect(doc.projects.isEmpty)
        #expect(doc.deleteProject(id) == nil)
    }

    @Test("A project becomes a launch list: in project order; already-running ones listed separately; returns nil when nothing is launchable")
    func launchOffer() throws {
        let a = entry("pnpm dev", origin: .tmux(session: "api", window: "pnpm dev"))
        let b = entry("ngrok http 3000", origin: .external(terminal: "Wave"))
        var doc = CommandBookDocument(entries: [a, b])
        let id = doc.addProject(name: "全套", items: [ProjectItem(entryID: b.id, session: nil, window: nil),
                                                  ProjectItem(entryID: a.id, session: "api", window: "pnpm dev")],
                              now: t0)
        doc.running.runs = [run(a, startedAt: 0, origin: a.origin)]
        let result = try #require(doc.launchOffer(for: id))
        #expect(result.offer.items.map(\.entryID) == [b.id, a.id])
        #expect(result.offer.items.last?.session == "api")
        #expect(result.offer.headline == "Start project “全套”")
        #expect(result.running == [a.id])
        let empty = doc.addProject(name: "空", items: [ProjectItem(entryID: UUID(), session: nil, window: nil)], now: t0)
        #expect(doc.launchOffer(for: empty) == nil)
    }
}
