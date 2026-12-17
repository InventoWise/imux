import Foundation
import Testing
@testable import CommandBook

@Suite("Undo: hide, remove rule, delete project")
struct CommandBookUndoTests {
    let t0 = Date(timeIntervalSince1970: 1_789_900_000)

    private func entry(_ command: String) -> CommandEntry {
        CommandEntry(id: UUID(), command: command, cwd: "/p", observed: ObservedKey(command: command, cwd: "/p"),
                     origin: .manual, needsCompletion: false, firstSeenAt: t0, lastSeenAt: t0, runCount: 0,
                     lastRun: nil)
    }

    @Test("Undo hide: one that wasn't pinned before hiding isn't pinned after undo either")
    func undoHideUnpinned() throws {
        let a = entry("a")
        var doc = CommandBookDocument(entries: [a])
        let hidden = doc.hide(a.id)
        doc.undo(try #require(hidden))
        #expect(doc.hidden.isEmpty && doc.pinned.isEmpty)
    }

    @Test("Undo remove rule: put back in the original position; ones already present aren't duplicated")
    func undoRemoveRule() throws {
        var doc = CommandBookDocument()
        doc.addRule(.program, value: "vim", now: t0)
        let added = doc.addRule(.program, value: "less", now: t0)
        let second = try #require(added)
        let removed = doc.removeRule(second)
        let undo = try #require(removed)
        doc.undo(undo)
        doc.undo(undo)
        #expect(doc.hideRules.map(\.value) == ["vim", "less"])
    }

    @Test("Undo delete project: put back in the original position")
    func undoDeleteProject() {
        let first = CommandProject(id: UUID(), name: "一", items: [], createdAt: t0, updatedAt: t0)
        let second = CommandProject(id: UUID(), name: "二", items: [], createdAt: t0, updatedAt: t0)
        var doc = CommandBookDocument(projects: [first, second])
        doc.projects.remove(at: 0)
        doc.undo(.deleteProject(first, index: 0))
        #expect(doc.projects.map(\.name) == ["一", "二"])
    }
}
