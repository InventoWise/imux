import SwiftUI
import TmuxCore

/// That lifecycle for overlays: kill-confirmation sheet, rename alerts (session and window), close-window confirmation,
/// and the actions the sidebar context menu needs.
///
/// **Why it was split out of `ContentView`**: that view already coordinates the main area's lifecycle: who is
/// on screen, who has focus, who should retire. Overlays are another, fully independent line (when to open, which one,
/// how state settles after closing). One type holding two unrelated lifecycles gathers defects
/// at where they interleave; this is not about line count, and splitting is not meant to shorten any file.
///
/// **Only one overlay at a time** (this is what the design's `overlay` state field means). The ⌘K jump panel was deleted 2026-10-28
/// (session search moved to the sidebar's first row, `SessionSearch`).
@MainActor
@Observable
public final class OverlayCoordinator {
    /// `.sheet(item:)` / `.alert` need `Identifiable`, so wrap it.
    public struct SessionRef: Identifiable, Equatable, Sendable { public let id: String }

    public var killTarget: SessionRef?
    public var renameTarget: SessionRef?
    public var renameDraft = ""
    /// Window sub-row "Rename…": the same kind of dialog, the target is a window ID.
    public var windowRenameTarget: SessionRef?
    public var windowRenameDraft = ""
    /// Confirmation when the window sub-row "Close window…" has a program running inside.
    public struct WindowClose: Identifiable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let command: String
    }
    public var windowCloseTarget: WindowClose?
    /// The pane the "package.json" script wants to run in is busy: awaiting confirmation of "Stop X and run" (`OverlayCoordinator+Scripts`).
    var scriptStop: ScriptStopRequest?
    /// Name of the program that did not stop after confirmed stop: say so, the command was not sent.
    var scriptStopFailure: String?

    public init() {}

    var renameBinding: Binding<Bool> {
        Binding(get: { [weak self] in self?.renameTarget != nil },
                set: { [weak self] in if !$0 { self?.renameTarget = nil } })
    }

    var windowRenameBinding: Binding<Bool> {
        Binding(get: { [weak self] in self?.windowRenameTarget != nil },
                set: { [weak self] in if !$0 { self?.windowRenameTarget = nil } })
    }

    var windowCloseBinding: Binding<Bool> {
        Binding(get: { [weak self] in self?.windowCloseTarget != nil },
                set: { [weak self] in if !$0 { self?.windowCloseTarget = nil } })
    }

    /// Whether to ask before closing a window: if every pane inside is idle at a shell prompt, close directly; otherwise return the name of the running program.
    /// The criterion is the same as "reuse idle window" (`isIdleShell`, injected by the command book); when not injected only shell names count.
    static func busyCommand(inWindow windowID: String, session: IMuxSession) -> String? {
        guard let snapshot = session.model.snapshot else { return nil }
        let shells: Set<String> = ["zsh", "bash", "sh", "fish", "-zsh", "-bash"]
        for pane in snapshot.panes(inWindow: windowID) {
            let idle = session.isIdleShell?(pane) ?? shells.contains(pane.currentCommand)
            if !idle { return pane.currentCommand }
        }
        return nil
    }

    /// `scripts` / `focusedPane` are only for the sidebar's "package.json" submenu (passed by `ContentView`); other call sites use the defaults.
    func sessionMenuActions(_ session: IMuxSession, scripts: ScriptRunEnvironment = .tmuxOnly,
                            focusedPane: @escaping () -> TmuxPaneInfo? = { nil }) -> SessionMenuActions {
        // ⌘T, sidebar "New session", the group header "+", "New session in folder…" share one path: after creating, find the id again by name and then reveal
        // (`newSession()` only returns the name).
        let newSession: (String?) -> Void = { cwd in
            session.showTerminal()
            Task {
                guard let name = await session.newSession(cwd: cwd),
                      let sid = session.model.sessions.first(where: { $0.name == name })?.sessionID
                else { return }
                session.reveal(sessionID: sid)
            }
        }
        var actions = SessionMenuActions(
            // Clicking a session / window row = return to the terminal (close the port / runbook view first if open, spec 2026-10-16-imux-port-view-design §3.2).
            open: { sid in
                session.showTerminal()
                session.reveal(sessionID: sid)
            },
            openWindow: { wid in
                session.showTerminal()
                Task { await session.show(windowID: wid) }
            },
            rename: { [weak self] sid in
                self?.renameDraft =
                    session.model.sessions.first { $0.sessionID == sid }?.name ?? ""
                self?.renameTarget = SessionRef(id: sid)
            },
            renameTo: { sid, name in Task { await session.renameSession(sid, to: name) } },
            detachOthers: { sid in Task { await session.detachOtherClients(from: sid) } },
            kill: { [weak self] sid in
                self?.killTarget = SessionRef(id: sid)
            },
            newSession: newSession,
            // The panel attaches to the current window; do not switch back to the terminal first when the port / runbook view is open: if cancelled, nothing should change,
            // and once chosen `newSession` switches by itself.
            newSessionInFolder: {
                let start = DirectoryPicker.startDirectory(sessions: session.model.sessions,
                                                           attachedSessionID: session.attachedSessionID,
                                                           home: session.model.home)
                let window = NSApp.keyWindow
                Task {
                    guard let path = await DirectoryPicker.choose(
                        startingAt: start,
                        prompt: L10n.tr("New Session", comment: "Sidebar button"),
                        in: window) else { return }
                    newSession(path)
                }
            },
            adoptDirectory: { sid, path in Task { await session.adoptDirectory(path, for: sid) } },
            togglePorts: { session.togglePorts() },
            toggleRunbook: { session.toggleRunbook() },
            renameWindow: { [weak self] wid in
                self?.windowRenameDraft = session.model.snapshot?.windows.first { $0.windowID == wid }?.name ?? ""
                self?.windowRenameTarget = SessionRef(id: wid)
            },
            moveWindowToNewSession: { wid in
                session.showTerminal()
                Task { await session.moveWindowToNewSession(wid) }
            },
            closeWindow: { [weak self] wid in
                guard let command = Self.busyCommand(inWindow: wid, session: session) else {
                    Task { await session.closeWindow(wid) }
                    return
                }
                let name = session.model.snapshot?.windows.first { $0.windowID == wid }?.name ?? wid
                self?.windowCloseTarget = WindowClose(id: wid, name: name, command: command)
            })
        actions.packageScripts = { [weak self] directory, sessionID in
            // Session row: that session's active pane, switch to it before running; group header: the on-screen focused pane.
            let pane = sessionID.map { session.model.activePane(in: $0) } ?? focusedPane()
            return self?.packageScriptsItem(directory: directory, pane: pane, session: session, environment: scripts) {
                session.showTerminal()
                if let sessionID { session.reveal(sessionID: sessionID) }
            }
        }
        actions.stopForeground = { [weak self] sessionID in
            self?.stopItem(pane: session.model.activePane(in: sessionID), session: session, environment: scripts) {
                session.showTerminal()
                session.reveal(sessionID: sessionID)
            }
        }
        return actions
    }

    /// Kill confirmation. **If no plan can be computed, show nothing**: `SessionKillPlan.plan` returning nil
    /// means the session is no longer in the snapshot (which is what happens when it is killed externally while the dialog is open).
    @ViewBuilder
    func killSheet(_ ref: SessionRef, _ session: IMuxSession) -> some View {
        if let snapshot = session.model.snapshot,
           let plan = SessionKillPlan.plan(sessionID: ref.id, snapshot: snapshot,
                                           attachedSessionID: session.attachedSessionID),
           let info = session.model.sessions.first(where: { $0.sessionID == ref.id }) {
            KillSessionSheet(
                sessionName: info.name,
                plan: plan,
                path: session.model.activePane(in: ref.id)?.currentPath,
                onCancel: { self.killTarget = nil },
                onConfirm: {
                    self.killTarget = nil
                    Task { await session.killSession(ref.id) }
                })
        } else {
            // When no plan can be computed give a sentence rather than a blank sheet: a blank one cannot be dismissed, a dead end.
            VStack(spacing: 12) {
                Text(L10n.tr("This session no longer exists", comment: "Kill session sheet")).font(IMuxMetric.ui(IMuxMetric.fontRow))
                Button(L10n.tr("OK", comment: "Button")) { self.killTarget = nil }.imuxButton(.plain)
            }
            .padding(24)
            .background(IMuxColor.sheet)
        }
    }

}

/// Attach the overlays to the body. A `ViewModifier` rather than stuffing another batch into `ContentView.body`:
/// the mount point and the state live in one file, so changing overlays need not open the view that already manages the main area.
struct IMuxOverlays: ViewModifier {
    let session: IMuxSession
    @Bindable var overlays: OverlayCoordinator

    func body(content: Content) -> some View {
        content
            .sheet(item: $overlays.killTarget) { ref in overlays.killSheet(ref, session) }
            .alert(L10n.tr("Rename Session", comment: "Rename alert title"), isPresented: overlays.renameBinding) {
                TextField(L10n.tr("Name", comment: "Rename field placeholder"), text: $overlays.renameDraft)
                Button(L10n.tr("Rename", comment: "Session title field")) {
                    guard let sid = overlays.renameTarget?.id else { return }
                    let name = overlays.renameDraft
                    overlays.renameTarget = nil
                    Task { await session.renameSession(sid, to: name) }
                }
                Button(L10n.tr("Cancel", comment: "Sheet button"), role: .cancel) { overlays.renameTarget = nil }
            }
            .alert(L10n.tr("Rename Window", comment: "Rename alert title"), isPresented: overlays.windowRenameBinding) {
                TextField(L10n.tr("Name", comment: "Rename field placeholder"), text: $overlays.windowRenameDraft)
                Button(L10n.tr("Rename", comment: "Session title field")) {
                    guard let wid = overlays.windowRenameTarget?.id else { return }
                    let name = overlays.windowRenameDraft
                    overlays.windowRenameTarget = nil
                    Task { await session.renameWindow(wid, to: name) }
                }
                Button(L10n.tr("Cancel", comment: "Sheet button"), role: .cancel) { overlays.windowRenameTarget = nil }
            }
            .alert(L10n.tr("Stop \(overlays.scriptStop?.running ?? "") and run the script?", comment: "package.json script stop alert title"),
                   isPresented: overlays.scriptStopBinding) {
                Button(L10n.tr("Stop and Run", comment: "package.json script stop alert button"), role: .destructive) {
                    overlays.stopAndRun(session: session)
                }
                Button(L10n.tr("Cancel", comment: "Sheet button"), role: .cancel) { overlays.scriptStop = nil }
            } message: {
                Text(L10n.tr("Sends Ctrl-C, waits for the prompt, then runs \(overlays.scriptStop?.command ?? "").", comment: "package.json script stop alert message"))
            }
            .alert(L10n.tr("\(overlays.scriptStopFailure ?? "") didn't stop", comment: "package.json script stop failed title"),
                   isPresented: overlays.scriptStopFailureBinding) {
                Button(L10n.tr("OK", comment: "Alert button"), role: .cancel) { overlays.scriptStopFailure = nil }
            } message: {
                Text(L10n.tr("The script was not sent.", comment: "package.json script stop failed message"))
            }
            // Cancel is the default (`.cancel` role): a program that was closed cannot be recovered.
            .alert(L10n.tr("Close window “\(overlays.windowCloseTarget?.name ?? "")”?", comment: "Close window alert title"),
                   isPresented: overlays.windowCloseBinding) {
                Button(L10n.tr("Close Window", comment: "Close window alert button"), role: .destructive) {
                    guard let wid = overlays.windowCloseTarget?.id else { return }
                    overlays.windowCloseTarget = nil
                    Task { await session.closeWindow(wid) }
                }
                Button(L10n.tr("Cancel", comment: "Sheet button"), role: .cancel) { overlays.windowCloseTarget = nil }
            } message: {
                Text(L10n.tr("\(overlays.windowCloseTarget?.command ?? "") is running in it and will be stopped.", comment: "Close window alert message"))
            }
    }
}
