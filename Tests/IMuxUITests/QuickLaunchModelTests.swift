import AppKit
import CommandBook
import Foundation
import Testing
@testable import IMuxUI

private struct NoProcessProbe: ProcessProbe {
    func summaries() throws -> [ProcessSummary] { [] }
    func details(pid: Int32) -> ProcessDetails? { nil }
}

@Suite("Quick launch overlay state")
@MainActor
struct QuickLaunchModelTests {
    let now = Date(timeIntervalSince1970: 1_789_800_000)

    /// a and b are pinned (in insertion order), c is in recent runs.
    private func store() -> (CommandBookStore, [UUID]) {
        let store = CommandBookStore()
        var ids: [UUID] = []
        store.update {
            ids.append($0.addManual(command: "pnpm dev", cwd: "/p/api", title: nil, now: now))
            ids.append($0.addManual(command: "ngrok http 3000", cwd: "/p/api", title: nil, now: now))
            ids.append($0.addManual(command: "ssh host", cwd: "/p", title: nil, now: now))
            $0.togglePin(ids[2])
        }
        return (store, ids)
    }

    @Test("Rows expand by column; up/down wraps modulo; changing the query resets the selection to zero, setting the same value leaves it alone")
    func movesAndResets() {
        let (store, ids) = store()
        let model = QuickLaunchModel(document: { store.document })
        #expect(model.rows.map(\.id) == ids)
        model.move(-1)
        #expect(model.selectedRow?.id == ids[2])
        model.move(1)
        #expect(model.selection == 0)
        model.move(1)
        model.query = ""
        #expect(model.selection == 1)
        model.query = "ngrok"
        #expect(model.selection == 0 && model.rows.map(\.id) == [ids[1]])
    }

    @Test("Footer follows the selected row's action")
    func footerFollowsAction() throws {
        let store = CommandBookStore()
        store.update { _ = $0.addManual(command: "deploy --token=\(SecretRedactor.placeholder)", cwd: "/",
                                        title: nil, now: now) }
        let model = QuickLaunchModel(document: { store.document })
        #expect(model.footer == "↩ Complete and run · ⌘P Pin · Right-click for More")
        #expect(QuickLaunchModel(document: { CommandBookDocument() }).isBookEmpty)
    }

    @Test("Only ⌘P is the pin key; also with Caps Lock; ⇧⌘P and a bare p don't count")
    func pinKey() {
        #expect(QuickLaunchModel.isPinToggle(modifiers: .command, characters: "p"))
        #expect(QuickLaunchModel.isPinToggle(modifiers: [.command, .capsLock], characters: "P"))
        #expect(!QuickLaunchModel.isPinToggle(modifiers: [.command, .shift], characters: "P"))
        #expect(!QuickLaunchModel.isPinToggle(modifiers: [], characters: "p"))
    }

    @Test("Coordinator: ⇧⌘K toggles the overlay; does not open while the edit sheet is open")
    func toggles() {
        let (store, ids) = store()
        let coordinator = CommandBookCoordinator(session: IMuxSession(), store: store, probe: NoProcessProbe(),
                                                 now: { self.now })
        coordinator.toggleQuickLaunch()
        #expect(coordinator.quickLaunch != nil)
        coordinator.toggleQuickLaunch()
        #expect(coordinator.quickLaunch == nil)
        coordinator.presentEditor(entryID: ids[0])
        coordinator.toggleQuickLaunch()
        #expect(coordinator.quickLaunch == nil)
    }

    @Test("Coordinator: ⌘P pins the selected row, selection follows it to its new column")
    func pinSelectionFollowsRow() {
        let (store, ids) = store()
        let coordinator = CommandBookCoordinator(session: IMuxSession(), store: store, probe: NoProcessProbe(),
                                                 now: { self.now })
        coordinator.toggleQuickLaunch()
        coordinator.quickLaunch?.move(-1)   // select c (recent runs column)
        coordinator.togglePinSelection()
        #expect(store.document.pinned == [ids[0], ids[1], ids[2]])
        #expect(coordinator.quickLaunch?.selectedRow?.id == ids[2])
    }

    @Test("Coordinator: activating a row that needs completion closes the overlay, then opens the edit sheet; adding a command also closes the overlay")
    func activateClosesOverlay() async throws {
        let store = CommandBookStore()
        var id: UUID?
        store.update { id = $0.addManual(command: "x \(SecretRedactor.placeholder)", cwd: "/", title: nil, now: now) }
        let entryID = try #require(id)
        let coordinator = CommandBookCoordinator(session: IMuxSession(), store: store, probe: NoProcessProbe(),
                                                 now: { self.now })
        coordinator.toggleQuickLaunch()
        let row = try #require(coordinator.quickLaunch?.selectedRow)
        await coordinator.activate(row)
        #expect(coordinator.quickLaunch == nil)
        #expect(coordinator.editor?.mode == .edit(entryID))
        coordinator.editor = nil
        coordinator.toggleQuickLaunch()
        coordinator.presentAdd(prefill: "make")
        #expect(coordinator.quickLaunch == nil)
    }
}
