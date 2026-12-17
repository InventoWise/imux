import AppKit
import CommandBook
import Foundation
import Testing
@testable import IMuxUI

@Suite("runbook view: ⌘Z decision and row / group header text")
@MainActor
struct CommandPanelTextTests {
    @Test("⌘Z is claimed only when there is something undoable and the focus is not in text input or the terminal")
    func undoKey() {
        #expect(CommandPanelKeys.isUndo(modifiers: .command, characters: "z", focusTakesKeys: false, canUndo: true))
        #expect(CommandPanelKeys.isUndo(modifiers: [.command, .capsLock], characters: "Z", focusTakesKeys: false,
                                        canUndo: true))
        #expect(!CommandPanelKeys.isUndo(modifiers: .command, characters: "z", focusTakesKeys: true, canUndo: true))
        #expect(!CommandPanelKeys.isUndo(modifiers: .command, characters: "z", focusTakesKeys: false,
                                         canUndo: false))
        #expect(!CommandPanelKeys.isUndo(modifiers: [.command, .shift], characters: "Z", focusTakesKeys: false,
                                         canUndo: true), "⇧⌘Z is redo, not claimed")
    }

    private let t = Date(timeIntervalSince1970: 1_789_900_000)

    private func row(_ status: CommandCatalog.Status, cwd: String = "/p/api", seen: TimeInterval = 0)
        -> CommandCatalog.Row {
        let entry = CommandEntry(id: UUID(), command: "pnpm dev", cwd: cwd, observed: ObservedKey(command: "pnpm dev", cwd: cwd),
                                 origin: .manual, needsCompletion: false, firstSeenAt: t,
                                 lastSeenAt: t.addingTimeInterval(-seen), runCount: 1, lastRun: nil)
        return CommandCatalog.Row(entry: entry, isPinned: false, status: status, project: "api")
    }

    @Test("status column: running / running in another terminal / needs completion / not running")
    func state() {
        #expect(RunbookText.state(.runningInTmux(session: "s", window: "w")) == "Running")
        #expect(RunbookText.state(.runningExternally(terminal: "Wave")) == "Running in Wave")
        #expect(RunbookText.state(.runningExternally(terminal: nil)) == "Running in another terminal")
        #expect(RunbookText.state(.needsCompletion) == "Needs completing")
        #expect(RunbookText.state(.idle) == "Not running")
    }

    @Test("\"Last Seen\" column: never-run ones show —; the folder column writes the home directory as ~, sibling directories with the same prefix do not count")
    func lastSeenAndFolder() {
        var never = row(.idle).entry
        never.runCount = 0
        #expect(RunbookText.lastSeen(never, now: t) == "—")
        #expect(RunbookText.lastSeen(row(.idle, seen: 7_200).entry, now: t) == "2 hours ago")
        #expect(RunbookText.folder("/Users/me", home: "/Users/me") == "~")
        #expect(RunbookText.folder("/Users/me/p/api", home: "/Users/me") == "~/p/api")
        #expect(RunbookText.folder("/Users/meow/x", home: "/Users/me") == "/Users/meow/x")
    }

    @Test("copy cd command: plain paths as is, wrapped in single quotes when there are spaces or quotes")
    func cdCommand() {
        #expect(RunbookText.cdCommand("/Users/me/Projects/shop/api") == "cd /Users/me/Projects/shop/api")
        #expect(RunbookText.cdCommand("/Users/me/项目") == "cd /Users/me/项目")
        #expect(RunbookText.cdCommand("/Users/me/My Repo") == "cd '/Users/me/My Repo'")
        #expect(RunbookText.cdCommand("/tmp/it's") == #"cd '/tmp/it'\''s'"#)
        #expect(RunbookText.cdCommand("/tmp/$HOME") == "cd '/tmp/$HOME'")
    }

    @Test("detail record row: ones that have run carry the count and last time, never-run ones say never run")
    func history() {
        let ran = RunbookText.history(row(.idle, seen: 120).entry, now: t)
        #expect(ran.hasPrefix("First recorded "))
        #expect(ran.hasSuffix(" · Ran 1 time · Last seen 2 minutes ago"))
        var never = row(.idle).entry
        never.runCount = 0
        #expect(RunbookText.history(never, now: t).hasSuffix(" · Never run"))
    }

    @Test("relative time: just now / minutes / hours / days / months", arguments: [
        (10.0, "Just now"), (120.0, "2 minutes ago"), (7_200.0, "2 hours ago"), (172_800.0, "2 days ago"), (86_400.0 * 90, "3 months ago"),
    ])
    func relative(age: TimeInterval, expected: String) {
        #expect(RunbookText.relative(t.addingTimeInterval(-age), now: t) == expected)
    }

    @Test("toolbar \"Hidden\" entry and the text of the project card header")
    func labels() {
        #expect(RunbookView.manageTitle(hidden: 20, rules: 2) == "20 hidden · 2 not collected")
        #expect(RunbookView.manageTitle(hidden: 0, rules: 1) == "1 not collected")
        let rows = [row(.runningInTmux(session: "s", window: nil)), row(.idle)]
        let id = UUID()
        #expect(RunbookView.projectSummary(RunbookLayout.Group(kind: .project(id), title: "g", rows: rows)) == "2 commands · 1/2 running")
        #expect(RunbookView.projectSummary(RunbookLayout.Group(kind: .project(id), title: "g", rows: [rows[1]])) == "1 command")
        #expect(RunbookView.projectSummary(RunbookLayout.Group(kind: .project(id), title: "g", rows: [rows[0]])) == "1 command · All running")
    }

    @Test("columns: when narrow hide the count first, then last seen, then project; the status column always stays")
    func columns() {
        #expect(RunbookColumns.fitting(width: 600) == RunbookColumns(project: false, lastRun: false, runs: false))
        #expect(RunbookColumns.fitting(width: 700) == RunbookColumns(project: true, lastRun: false, runs: false))
        #expect(RunbookColumns.fitting(width: 780) == RunbookColumns(project: true, lastRun: true, runs: false))
        #expect(RunbookColumns.fitting(width: 1000) == RunbookColumns(project: true, lastRun: true, runs: true))
    }

    @Test("content: with a query ignore the scope and search everything flat; without one follow the scope")
    func content() {
        var doc = CommandBookDocument(entries: [row(.idle).entry])
        let entry = doc.entries[0]
        doc.addProject(name: "web", items: [ProjectItem(entryID: entry.id, session: nil, window: nil)], now: t)
        guard case .projects(let groups) = RunbookView.content(doc, scope: .projects, query: "", sortKey: nil, ascending: true, home: "/h") else {
            Issue.record("The projects scope should be cards"); return
        }
        #expect(groups.map(\.title) == ["web"])
        guard case .flat(_, let rows, let isResults) = RunbookView.content(doc, scope: .projects, query: "pnpm", sortKey: nil, ascending: true, home: "/h") else {
            Issue.record("Should be flat with a query"); return
        }
        #expect(isResults && rows.map(\.id) == [entry.id])
        #expect(RunbookView.counts(doc, home: "/h") == [.projects: 1, .frequent: 1, .all: 1], "manually added count as frequent")
    }

    @Test("↑↓: the projects scope chains in card order; the same command in two projects is two rows; no wrap-around at the ends")
    func keyboardOrder() {
        let a = row(.idle), b = row(.idle), c = row(.idle)
        let content = RunbookView.Content.projects([
            RunbookLayout.Group(kind: .project(UUID()), title: "web", rows: [a, b]),
            RunbookLayout.Group(kind: .project(UUID()), title: "api", rows: [a, c]),
        ])
        let all = RunbookView.visibleKeys(content).map(\.key)
        #expect(RunbookView.visibleKeys(content).map(\.row.id) == [a.id, b.id, a.id, c.id])
        #expect(Set(all).count == 4, "a is in two projects, the keys must not collide")
        let flat = RunbookView.visibleKeys(.flat(id: "all", rows: [c, b], isResults: false)).map(\.row.id)
        #expect(flat == [c.id, b.id])
        #expect(RunbookView.step(from: nil, by: 1, in: all) == all.first)
        #expect(RunbookView.step(from: nil, by: -1, in: all) == all.last)
        #expect(RunbookView.step(from: all[0], by: -1, in: all) == all[0], "no wrap-around at the ends")
        #expect(RunbookView.step(from: all[1], by: 1, in: all) == all[2])
        #expect(RunbookView.step(from: "gone", by: 1, in: all) == all.first, "if the selected row is gone start from the top")
        #expect(RunbookView.step(from: nil, by: 1, in: []) == nil)
    }

    @Test("auto backup banner: appears only when something is restorable; after dismissal not again for the same batch, appears again when the batch changes")
    func restoreBanner() {
        #expect(!RunbookRestoreBanner.shows(restorable: [], dismissed: nil))
        #expect(RunbookRestoreBanner.shows(restorable: ["web", "api"], dismissed: nil))
        #expect(!RunbookRestoreBanner.shows(restorable: ["web", "api"], dismissed: ["api", "web"]))
        #expect(RunbookRestoreBanner.shows(restorable: ["web"], dismissed: ["api", "web"]), "restored one, the batch changed")
    }

    @Test("directory split into parent + last component: the last component is not truncated; not split when there is no parent")
    func splitPathKeepsLastComponent() {
        #expect(CopyableText.splitPath("~/Projects/Acme/shop/app-api")! == ("~/Projects/Acme/shop/", "app-api"))
        #expect(CopyableText.splitPath("/repo")! == ("/", "repo"))
        #expect(CopyableText.splitPath("~") == nil)
        #expect(CopyableText.splitPath("/") == nil)
        #expect(CopyableText.splitPath("a/") == nil)
    }
}
