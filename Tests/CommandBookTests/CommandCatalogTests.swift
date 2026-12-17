import Foundation
import Testing
@testable import CommandBook

@Suite("Quick launch: columns, search, status")
struct CommandCatalogTests {
    let home = "/Users/u"
    let base = Date(timeIntervalSince1970: 1_789_800_000)

    private func entry(_ command: String, cwd: String, seen offset: TimeInterval,
                       origin: EntryOrigin = .external(terminal: nil), needsCompletion: Bool = false,
                       title: String? = nil) -> CommandEntry {
        let at = base.addingTimeInterval(offset)
        return CommandEntry(id: UUID(), command: command, cwd: cwd,
                            observed: ObservedKey(command: command, cwd: cwd), origin: origin,
                            needsCompletion: needsCompletion, firstSeenAt: at, lastSeenAt: at,
                            runCount: 1, lastRun: RunIdentity(pid: 1, startedAt: at), title: title)
    }

    private func run(_ entry: CommandEntry, _ origin: EntryOrigin) -> RunRecord {
        RunRecord(entryID: entry.id, run: RunIdentity(pid: Int32.random(in: 100...9_999), startedAt: base),
                  shell: RunIdentity(pid: 1, startedAt: base), origin: origin)
    }

    private func ids(_ sections: [CommandCatalog.Section]) -> [[UUID]] { sections.map { $0.rows.map(\.id) } }

    @Test("Empty query: pinned on top in the user's order; the rest by last-seen time descending")
    func emptyQuery() {
        let a = entry("pnpm dev", cwd: "/Users/u/p/api", seen: 0)
        let b = entry("ngrok http 3000", cwd: "/Users/u/p/api", seen: 300)
        let c = entry("ssh host", cwd: "/Users/u", seen: 100)
        let d = entry("htop-like", cwd: "/Users/u", seen: 200)
        let doc = CommandBookDocument(entries: [a, b, c, d], pinned: [d.id, a.id])
        let sections = CommandCatalog.sections(doc, query: "", home: home)
        #expect(sections.map(\.kind) == [.pinned, .recent])
        #expect(ids(sections) == [[d.id, a.id], [b.id, c.id]])
        #expect(sections.map(\.title) == ["Pinned", "Recently Run"])
    }

    @Test("Status and Return action: runs in tmux > runs externally > needs completion > idle")
    func statusesAndActions() throws {
        let tmux = entry("ngrok http 3000", cwd: "/p", seen: 0)
        let external = entry("ssh host", cwd: "/p", seen: 0)
        let incomplete = entry("deploy --token=‹需补全›", cwd: "/p", seen: 0, needsCompletion: true)
        let idle = entry("make", cwd: "/p", seen: 0)
        var doc = CommandBookDocument(entries: [tmux, external, incomplete, idle])
        doc.running.runs = [run(tmux, .external(terminal: "Wave")), run(tmux, .tmux(session: "s", window: "ngrok")),
                            run(external, .external(terminal: "Wave"))]
        let rows = Dictionary(uniqueKeysWithValues: CommandCatalog.sections(doc, query: "", home: home)
            .flatMap(\.rows).map { ($0.id, $0) })
        #expect(rows[tmux.id]?.status == .runningInTmux(session: "s", window: "ngrok"))
        #expect(rows[tmux.id]?.action == .switchTo(session: "s", window: "ngrok"))
        #expect(rows[external.id]?.action == .showWhere(terminal: "Wave"))
        #expect(rows[incomplete.id]?.action == .complete)
        #expect(rows[idle.id]?.action == .run)
        #expect(CommandCatalog.PrimaryAction.run.footerLabel == "Run and switch to it")
    }

    @Test("Search is case-insensitive; command matches rank before project-name matches, even if the latter is more recent")
    func rankByMatchPosition() {
        let byCommand = entry("api-server start", cwd: "/x", seen: 0)
        let byProject = entry("make", cwd: "/Users/u/api", seen: 500)
        let unrelated = entry("top", cwd: "/y", seen: 900)
        let doc = CommandBookDocument(entries: [byCommand, byProject, unrelated])
        #expect(ids(CommandCatalog.sections(doc, query: "API", home: home)) == [[byCommand.id, byProject.id]])
    }

    @Test("Searchable by session name and by name; when nothing matches no column is returned")
    func searchSessionAndTitle() {
        let inOps = entry("run", cwd: "/y", seen: 0, origin: .tmux(session: "ops", window: "w"))
        let titled = entry("node server.js", cwd: "/z", seen: 0, title: "本地服务")
        let doc = CommandBookDocument(entries: [inOps, titled])
        #expect(ids(CommandCatalog.sections(doc, query: "ops", home: home)) == [[inOps.id]])
        #expect(ids(CommandCatalog.sections(doc, query: "本地", home: home)) == [[titled.id]])
        #expect(CommandCatalog.sections(doc, query: "zzz", home: home).isEmpty)
    }

    @Test("When searching, the pinned column still keeps the user's order (at the same match position)")
    func pinnedOrderSurvivesSearch() {
        let a = entry("pnpm dev", cwd: "/p", seen: 0)
        let b = entry("pnpm build", cwd: "/p", seen: 900)
        let doc = CommandBookDocument(entries: [a, b], pinned: [a.id, b.id])
        #expect(ids(CommandCatalog.sections(doc, query: "pnpm", home: home)) == [[a.id, b.id]])
    }

    @Test("Project name: last component of the working directory; home directory written as ~")
    func projectName() {
        #expect(CommandCatalog.project(of: "/Users/u/p/api", home: home) == "api")
        #expect(CommandCatalog.project(of: "/Users/u", home: home) == "~")
        #expect(CommandCatalog.project(of: "/", home: home) == "/")
    }
}
