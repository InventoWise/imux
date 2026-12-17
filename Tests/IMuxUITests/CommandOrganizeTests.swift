import CommandBook
import Foundation
import Testing
@testable import IMuxUI

private struct NoProcessProbe: ProcessProbe {
    func summaries() throws -> [ProcessSummary] { [] }
    func details(pid: Int32) -> ProcessDetails? { nil }
}

@Suite("organize: hide, rules, undo, project editing")
@MainActor
struct CommandOrganizeTests {
    let now = Date(timeIntervalSince1970: 1_789_900_000)

    /// Three manually added commands (all pinned); b runs in tmux's s:b.
    private func coordinator() -> (CommandBookCoordinator, [UUID]) {
        let store = CommandBookStore()
        var ids: [UUID] = []
        store.update { doc in
            ids = ["vim notes.md", "pnpm dev", "node server.js"].map {
                doc.addManual(command: $0, cwd: "/p", title: nil, now: now)
            }
            doc.running.runs = [RunRecord(entryID: ids[1], run: RunIdentity(pid: 9, startedAt: now),
                                          shell: RunIdentity(pid: 8, startedAt: now),
                                          origin: .tmux(session: "s", window: "b"))]
        }
        let coordinator = CommandBookCoordinator(session: IMuxSession(), store: store, probe: NoProcessProbe(),
                                                 now: { self.now })
        return (coordinator, ids)
    }

    @Test("undo after hide: back to the original pinned position; with a notice")
    func hideThenUndo() {
        let (coordinator, ids) = coordinator()
        coordinator.hide(ids[1])
        #expect(coordinator.store.document.isHidden(ids[1]))
        #expect(coordinator.canUndo)
        #expect(coordinator.session.model.notice?.contains("Undo") == true)
        coordinator.undo()
        #expect(!coordinator.store.document.isHidden(ids[1]))
        #expect(coordinator.store.document.pinned == ids)
        #expect(!coordinator.canUndo)
    }

    @Test("stop collecting: interpreters by the whole command, others by program name plus a rule, and this one is hidden")
    func stopCollecting() {
        let (coordinator, ids) = coordinator()
        coordinator.stopCollecting(entryID: ids[0])
        coordinator.stopCollecting(entryID: ids[2])
        let rules = coordinator.store.document.hideRules
        #expect(rules.map(\.kind) == [.program, .command])
        #expect(rules.map(\.value) == ["vim", "node server.js"])
        #expect(coordinator.store.document.hidden == [ids[0], ids[2]])
    }

    @Test("undo after removing a rule: the rule comes back")
    func removeRuleThenUndo() throws {
        let (coordinator, ids) = coordinator()
        coordinator.stopCollecting(entryID: ids[0])
        let rule = try #require(coordinator.store.document.hideRules.first)
        coordinator.removeRule(rule.id)
        #expect(coordinator.store.document.hideRules.isEmpty)
        coordinator.undo()
        #expect(coordinator.store.document.hideRules == [rule])
    }

    @Test("after restoring in \"Hidden\", that hide step on the stack is void: pressing undo again will not pin it by accident")
    func unhideDropsPendingUndo() {
        let (coordinator, ids) = coordinator()
        coordinator.hide(ids[1])
        coordinator.unhide(ids[1])
        #expect(!coordinator.canUndo)
        #expect(coordinator.store.document.pinned == [ids[0], ids[2]])
    }

    @Test("an edited entry can also be un-collected: the rule is built from the observation key, not the edited command text")
    func stopCollectingEditedEntry() throws {
        let (coordinator, _) = coordinator()
        var id: UUID?
        coordinator.store.update { doc in
            let created = doc.addManual(command: "vim a.md", cwd: "/p", title: nil, now: now)
            if let index = doc.entries.firstIndex(where: { $0.id == created }) {
                doc.entries[index].runCount = 1   // treat as observed: editing no longer changes the observation key
            }
            doc.applyEdit(id: created, command: "nvim a.md", cwd: "/p", title: nil, now: now)
            id = created
        }
        coordinator.stopCollecting(entryID: try #require(id))
        #expect(coordinator.store.document.hideRules.map(\.value) == ["vim"])
    }

    @Test("while the same one is starting, clicking run again does not start another")
    func runIsNotReentrant() async {
        let (coordinator, ids) = coordinator()
        coordinator.launching.insert(ids[0])
        #expect(await coordinator.run(entryID: ids[0]) == nil)
    }

    @Test("undo stack has at most 20 steps")
    func undoLimit() {
        let (coordinator, _) = coordinator()
        var extra: [UUID] = []
        coordinator.store.update { doc in
            extra = (0..<25).map { doc.addManual(command: "cmd \($0)", cwd: "/p", title: nil, now: now) }
        }
        extra.forEach(coordinator.hide)
        #expect(coordinator.undoStack.count == 20)
    }

    @Test("save running ones as a project: carries the running items; sheet closes after saving; deletion is undoable")
    func saveRunningAsProject() throws {
        let (coordinator, ids) = coordinator()
        coordinator.presentSaveRunningAsProject()
        let editor = try #require(coordinator.projectEditor)
        #expect(editor.heading == "New Project" && editor.name == "Project 1")
        #expect(editor.items == [ProjectItem(entryID: ids[1], session: "s", window: "b")])
        coordinator.commitProjectEditor()
        #expect(coordinator.projectEditor == nil)
        let project = try #require(coordinator.store.document.projects.first)
        coordinator.deleteProject(project.id)
        #expect(coordinator.store.document.projects.isEmpty)
        coordinator.undo()
        #expect(coordinator.store.document.projects == [project])
    }

    @Test("project editing: candidates exclude those already in the project; add, move, delete; an empty project cannot be saved")
    func projectEditorModel() throws {
        let (coordinator, ids) = coordinator()
        coordinator.presentNewProject(items: [])
        let editor = try #require(coordinator.projectEditor)
        #expect(!editor.canSave)
        editor.add(ids[0])
        editor.add(ids[2])
        editor.add(ids[0])
        #expect(editor.items.map(\.entryID) == [ids[0], ids[2]])
        #expect(!editor.candidates.contains { $0.id == ids[0] })
        editor.pickerQuery = "PNPM"
        #expect(editor.candidates.map(\.id) == [ids[1]])
        editor.move(at: 1, by: -1)
        #expect(editor.items.map(\.entryID) == [ids[2], ids[0]])
        editor.remove(at: 0)
        #expect(editor.items.map(\.entryID) == [ids[0]])
        #expect(editor.command(for: editor.items[0]) == "vim notes.md")
        #expect(editor.destination(for: editor.items[0]) == "In a new session")
        #expect(editor.canSave && editor.isDirty)
    }

    @Test("edit an existing project and save; Quick Launch is not opened while the project edit sheet is open")
    func editExistingProject() throws {
        let (coordinator, ids) = coordinator()
        var projectID: UUID?
        coordinator.store.update {
            projectID = $0.addProject(name: "full set", items: [ProjectItem(entryID: ids[1], session: "s", window: "b")],
                                  now: now)
        }
        coordinator.presentProjectEditor(projectID: try #require(projectID))
        let editor = try #require(coordinator.projectEditor)
        #expect(editor.heading == "Edit Project" && !editor.isDirty)
        #expect(editor.destination(for: editor.items[0]) == "Back to session “s”")
        coordinator.toggleQuickLaunch()
        #expect(coordinator.quickLaunch == nil)
        editor.name = "backend full set"
        coordinator.commitProjectEditor()
        #expect(coordinator.store.document.projects.first?.name == "backend full set")
    }

    @Test("add to project: no duplicates, with a notice")
    func addToProject() throws {
        let (coordinator, ids) = coordinator()
        var projectID: UUID?
        coordinator.store.update { projectID = $0.addProject(name: "full set", items: [], now: now) }
        let id = try #require(projectID)
        coordinator.addToProject(id, entryID: ids[0])
        coordinator.addToProject(id, entryID: ids[0])
        #expect(coordinator.store.document.project(id: id)?.items.count == 1)
        #expect(coordinator.session.model.notice?.contains("full set") == true)
    }
}
