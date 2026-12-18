import AppKit
import CommandBook
import SwiftUI

/// The context menu of a command and the row-end "…" menu, shared by the quick launch overlay and the Runbook panel (runbook spec §3.1).
/// Close the overlay before performing the action: when called from the panel the overlay was not open anyway, and `closeQuickLaunch()` does nothing.
///
/// The same design as the context menus of the terminal area, file browser and port list (owner decision, 2026-10-26): grouped by category, each item with an icon —
/// run / organize (edit, pin, group) / copy and Finder / hide. Icons use `Label`, which macOS menus show as a leading icon.
struct CommandRowMenu: View {
    let row: CommandCatalog.Row
    let coordinator: CommandBookCoordinator
    /// The target group this row belongs to: when present there is an extra item "Remove from "name"".
    var goal: (id: UUID, name: String)? = nil

    var body: some View {
        switch row.status {
        case .runningInTmux:
            item(L10n.tr("Switch to It", comment: "Command menu"), "arrow.right.circle") { perform() }
            item(L10n.tr("Run Another Copy in iMux", comment: "Command menu"), "plus.square.on.square") { runAnother() }
        case .runningExternally:
            item(L10n.tr("Run Another Copy in iMux", comment: "Command menu"), "plus.square.on.square") { runAnother() }
        case .needsCompletion:
            item(L10n.tr("Complete and Run…", comment: "Command menu"), "pencil.and.list.clipboard") { coordinator.presentEditor(entryID: row.id) }
        case .idle:
            item(L10n.tr("Run", comment: "Command menu"), "play") { perform() }
        }
        Divider()
        item(L10n.tr("Edit…", comment: "Menu item"), "square.and.pencil") { coordinator.presentEditor(entryID: row.id) }
        // No "Move Up / Move Down": the pinned order only affects the sequence within a directory group; the target group's order is arranged in the edit sheet.
        item(row.isPinned ? L10n.tr("Unpin", comment: "Command action") : L10n.tr("Pin", comment: "Command action"),
             row.isPinned ? "pin.slash" : "pin") { coordinator.togglePin(row.id) }
        Menu {
            ForEach(coordinator.store.document.projects) { project in
                Button(project.name) { coordinator.addToProject(project.id, entryID: row.id) }
                    .disabled(project.items.contains { $0.entryID == row.id })
            }
            if !coordinator.store.document.projects.isEmpty { Divider() }
            item(L10n.tr("New Project…", comment: "Command panel menu; a project groups commands"), "plus") {
                coordinator.presentNewProject(items: coordinator.store.document.projectItem(for: row.id).map { [$0] } ?? [])
            }
        } label: {
            Label(L10n.tr("Add to Project", comment: "Command menu"), systemImage: "folder.badge.plus")
        }
        if let goal {
            item(L10n.tr("Remove from “\(goal.name)”", comment: "Command menu"), "minus.circle") { coordinator.removeFromProject(goal.id, entryID: row.id) }
        }
        Divider()
        item(L10n.tr("Copy Command", comment: "Command menu"), "doc.on.doc") { copy(row.entry.command, L10n.tr("Command copied", comment: "Notice")) }
        item(L10n.tr("Copy Folder", comment: "Port menu"), "folder") { copy(row.entry.cwd, L10n.tr("Folder copied", comment: "Notice")) }
        item(L10n.tr("Show in Finder", comment: "File menu"), FileCommands.finderIcon) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.entry.cwd)])
        }
        Divider()
        // An undoable operation shows no confirmation dialog (HIG): after hiding, press ⌘Z or restore under "Hidden".
        item(L10n.tr("Hide This Command", comment: "Command menu"), "eye.slash") { coordinator.hide(row.id) }
        // Wording goes by the observation key, the same value `stopCollecting` uses to build the rule.
        item(Self.stopCollectingTitle(row.entry.observed.command), "nosign") { coordinator.stopCollecting(entryID: row.id) }
    }

    private func item(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: icon) }
    }

    /// "Stop Collecting vim" or "Stop Collecting This Command" (an interpreter can only go by the whole command, spec §5.1).
    static func stopCollectingTitle(_ command: String) -> String {
        HideRule.suggestion(for: command).kind == .program
            ? L10n.tr("Stop Collecting \(HideRule.suggestion(for: command).value)", comment: "Command menu; argument is a program name")
            : L10n.tr("Stop Collecting This Command", comment: "Command menu")
    }

    private func perform() {
        coordinator.closeQuickLaunch()
        Task { await coordinator.perform(row.action, entryID: row.id) }
    }

    /// Starting another copy when one is already running must be an explicit request (spec §7.1: a duplicate launch almost always collides on a port, so it is not the default).
    private func runAnother() {
        coordinator.closeQuickLaunch()
        Task { await coordinator.run(entryID: row.id) }
    }

    private func copy(_ text: String, _ notice: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        coordinator.session.model.setNotice(notice)
    }
}
