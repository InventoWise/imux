import CommandBook
import Foundation
import Testing
@testable import IMuxUI

/// Empty probe: nested in a `@MainActor` suite it would inherit isolation and could not satisfy `ProcessProbe: Sendable`, so it sits at file level.
private struct NoProcessProbe: ProcessProbe {
    func summaries() throws -> [ProcessSummary] { [] }
    func details(pid: Int32) -> ProcessDetails? { nil }
}

@Suite("state of the edit / add sheet")
@MainActor
struct EntryEditorModelTests {
    let now = Date(timeIntervalSince1970: 1_789_800_000)
    let home = "/Users/tester"

    @Test("add: an empty command cannot be saved; it can be saved with content; changes count as dirty")
    func addValidation() {
        let model = EntryEditorModel(mode: .add, command: "", cwd: NSTemporaryDirectory(), title: "", home: home)
        #expect(model.heading == "Add Command")
        #expect(!model.canSave && !model.isDirty)
        model.command = "  make serve  "
        #expect(model.canSave && model.canSaveAndRun && model.isDirty)
    }

    @Test("working directory: blank is the home directory, ~ expands to an absolute path")
    func normalizesDirectory() {
        let model = EntryEditorModel(mode: .add, command: "x", cwd: "  ", title: "", home: home)
        #expect(model.normalizedCwd == home)
        model.cwd = "~/p/api"
        #expect(model.normalizedCwd == "/Users/tester/p/api")
        model.cwd = "~"
        #expect(model.normalizedCwd == home)
    }

    @Test("directory does not exist: only warns, still can be saved")
    func missingDirectoryWarnsOnly() {
        let model = EntryEditorModel(mode: .add, command: "x", cwd: "/nonexistent-\(UUID().uuidString)",
                                     title: "", home: home)
        #expect(model.directoryWarning?.hasPrefix("Folder not found") == true)
        #expect(model.canSave)
        model.cwd = NSTemporaryDirectory()
        #expect(model.directoryWarning == nil)
    }

    @Test("placeholders remain: can save, cannot save and run, and explains why")
    func placeholderBlocksRun() {
        let model = EntryEditorModel(mode: .add, command: "deploy --token=\(SecretRedactor.placeholder)",
                                     cwd: "/", title: "", home: home)
        #expect(model.canSave && !model.canSaveAndRun)
        #expect(model.runBlockedReason?.contains(SecretRedactor.placeholder) == true)
    }

    @Test("save add: written to the document and pinned; save edit: changes that entry")
    func saves() throws {
        let store = CommandBookStore()
        let add = EntryEditorModel.adding(prefill: "make serve", cwd: "/p")
        let id = try #require(add.save(into: store, now: now))
        #expect(store.document.pinned == [id])
        let edit = EntryEditorModel.editing(try #require(store.document.entry(id: id)))
        #expect(edit.heading == "Edit Command" && !edit.isDirty)
        edit.title = "Local service"
        #expect(edit.save(into: store, now: now) == id)
        #expect(store.document.entry(id: id)?.title == "Local service")
    }

    @Test("name: filled with the currently displayed name when editing; not stored when unchanged or still the auto-derived name, and the name keeps following the command")
    func nameFollowsCommandUntilChanged() throws {
        let store = CommandBookStore()
        let id = try #require(EntryEditorModel.adding(prefill: "ssh ec2-user@ccp-prod-sp", cwd: "/p").save(into: store, now: now))
        let edit = EntryEditorModel.editing(try #require(store.document.entry(id: id)))
        #expect(edit.title == "ssh ccp-prod-sp", "what is filled in is the name seen in the runbook")
        #expect(!edit.isDirty)
        edit.command = "ssh ec2-user@ccp-prod-na"
        #expect(edit.autoName == "ssh ccp-prod-na", "the grey text when left empty follows the command")
        edit.save(into: store, now: now)
        let saved = try #require(store.document.entry(id: id))
        #expect(saved.title == nil, "the name is still the one auto-derived when opened: not stored, the display name follows the new command")
        #expect(CommandNaming.displayName(for: saved) == "ssh ccp-prod-na")
        let rename = EntryEditorModel.editing(saved)
        rename.title = "  CCP South America  "
        rename.save(into: store, now: now)
        #expect(store.document.entry(id: id)?.title == "CCP South America")
        let clear = EntryEditorModel.editing(try #require(store.document.entry(id: id)))
        #expect(clear.title == "CCP South America")
        clear.title = ""
        clear.save(into: store, now: now)
        #expect(store.document.entry(id: id)?.title == nil, "clearing = back to automatic")
    }

    @Test("note: multiple lines saved as is (only leading and trailing whitespace trimmed), clearing deletes it; can also be written when adding")
    func notes() throws {
        let store = CommandBookStore()
        let add = EntryEditorModel.adding(prefill: "ngrok http 13000", cwd: "/p")
        add.note = "\n  For app-api\nStart the VPN first  \n"
        let id = try #require(add.save(into: store, now: now))
        #expect(store.document.entry(id: id)?.note == "For app-api\nStart the VPN first")
        let edit = EntryEditorModel.editing(try #require(store.document.entry(id: id)))
        #expect(edit.note == "For app-api\nStart the VPN first" && !edit.isDirty)
        edit.note = "   "
        #expect(edit.isDirty)
        edit.save(into: store, now: now)
        #expect(store.document.entry(id: id)?.note == nil)
    }

    @Test("coordinator: opening edit carries that entry; opening add carries the prefilled command")
    func coordinatorPresents() throws {
        let store = CommandBookStore()
        var created: UUID?
        store.update { created = $0.addManual(command: "pnpm dev", cwd: "/p", title: nil, now: now) }
        let id = try #require(created)
        let coordinator = CommandBookCoordinator(session: IMuxSession(), store: store, probe: NoProcessProbe(),
                                                 now: { self.now })
        coordinator.presentEditor(entryID: id)
        #expect(coordinator.editor?.mode == .edit(id))
        coordinator.presentAdd(prefill: "ngrok http 3000")
        #expect(coordinator.editor?.mode == .add)
        #expect(coordinator.editor?.command == "ngrok http 3000")
        #expect(coordinator.editor?.cwd == NSHomeDirectory())   // falls back to the home directory when there is no connection
    }
}
