import CommandBook
import Foundation

/// "Stop (Ctrl-C) / Restart" in the port view detail (spec 2026-10-16-imux-port-view-design §3.4).
///
/// Only valid when "the pane's foreground is this service": Ctrl-C goes only to the foreground process group, and when the foreground is an idle shell
/// the listener can only be a background job (`&`) that Ctrl-C cannot stop; then the port view falls back to "Kill process" (SIGTERM).
/// Stop reuses Reclaim memory's controlled stop (`stopPane`); rerun uses the command recorded in the command book, not shell history
/// (under SHARE_HISTORY, ↑ may fetch another pane's command).
struct PaneControl: Equatable {
    let paneID: String
    /// Foreground program name (`node`), used in the receipt.
    let name: String
    let command: String?
    let cwd: String?
    /// Why it cannot restart (hover explanation); nil = can restart.
    let restartBlocker: String?

    var canRestart: Bool { restartBlocker == nil }
}

extension CommandBookCoordinator {
    /// nil = the pane is gone, or its foreground is an idle shell (Ctrl-C cannot stop a background job).
    func paneControl(paneID: String) -> PaneControl? {
        guard let pane = session.model.snapshot?.pane(paneID) else { return nil }
        let command = paneProcesses.command(of: paneID, fallback: pane.currentCommand)
        guard ProcessCategory.classify(command: command) != .idleShell else { return nil }
        let run = store.document.running.runs.first { $0.shell.pid == pane.panePID && $0.lostAt == nil }
        let entry = run.flatMap { store.document.entry(id: $0.entryID) }
        let blocker = ReclaimPlan.rerunBlocker(entry.map(\.needsCompletion))
        return PaneControl(paneID: paneID, name: command ?? pane.currentCommand,
                           command: blocker == nil ? entry?.command : nil,
                           cwd: blocker == nil ? entry?.cwd : nil,
                           restartBlocker: blocker)
    }

    /// Stop: Ctrl-C, wait to return to the prompt. Returns a receipt.
    func stop(_ control: PaneControl) async -> String {
        guard await stopPane(control.paneID) else {
            return L10n.tr("\(control.name) did not stop within 5 seconds. Click again to send another Ctrl-C, or handle it in the pane.", comment: "Port view stop result")
        }
        return L10n.tr("Stopped \(control.name) (\(control.paneID) is back at the prompt)", comment: "Port view stop result")
    }

    /// Restart: after stopping, rerun the command from the command book; if the directory differs from the pane's current directory, prefix `cd`.
    func restart(_ control: PaneControl) async -> String {
        guard let command = control.command, let cwd = control.cwd else {
            return control.restartBlocker ?? L10n.tr("Don't know how to rerun it", comment: "Restart result")
        }
        guard await stopPane(control.paneID) else {
            return L10n.tr("\(control.name) did not stop within 5 seconds, so it was not rerun. Click again, or handle it in the pane.", comment: "Restart result")
        }
        let currentPath = session.model.snapshot?.pane(control.paneID)?.currentPath
        session.typeCommand(ReclaimPlan.typedText(command: command, cwd: cwd, currentPath: currentPath),
                            into: control.paneID)
        return L10n.tr("Reran in \(control.paneID): \(command)", comment: "Restart result")
    }
}
