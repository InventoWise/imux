import CommandBook
import Foundation

/// Actions used by quick launch, the edit sheet and the menus. Kept apart from `CommandBookCoordinator` itself: the main file handles banners and the launch sheet,
/// and this one handles "what to do with a command".
extension CommandBookCoordinator {
    /// The directory of the active pane of the current window of the current session; the home directory when not connected. Used to prefill when adding a command:
    /// the user most likely wants to note a command down while in this project.
    var currentDirectory: String {
        guard let windowID = session.model.selectedWindowID,
              let path = session.model.activePane(inWindow: windowID)?.currentPath,
              !path.isEmpty else { return NSHomeDirectory() }
        return path
    }

    public func presentEditor(entryID: UUID) {
        guard let entry = store.document.entry(id: entryID) else { return }
        closeQuickLaunch()
        editor = .editing(entry)
    }

    public func presentAdd(prefill: String = "") {
        closeQuickLaunch()
        editor = .adding(prefill: prefill, cwd: currentDirectory)
    }

    public func togglePin(_ id: UUID) { store.update { $0.togglePin(id) } }

    public func movePinned(_ id: UUID, by offset: Int) { store.update { $0.movePinned(id, by: offset) } }

    /// What happens on Return / clicking a row (spec §7.1, §8.2).
    public func perform(_ action: CommandCatalog.PrimaryAction, entryID: UUID) async {
        switch action {
        case .run:
            await run(entryID: entryID)
        case .switchTo(let name, let window):
            await switchTo(sessionName: name, window: window)
        case .showWhere(let terminal):
            session.model.setNotice(terminal.map { name in
                L10n.tr("It is running in \(name). To run another copy in iMux, use the context menu.", comment: "Notice")
            } ?? L10n.tr("It is running in another terminal. To run another copy in iMux, use the context menu.", comment: "Notice"))
        case .complete:
            presentEditor(entryID: entryID)
        }
    }

    /// Opens a new window in the current session to run this one, and switches to it (spec §7.1). When not connected, bootstrap first (§7.4).
    /// One that needs completing is not run: open the edit sheet; one whose directory does not exist is not run: show a notice and open the edit sheet (§7.1).
    /// For an entry already running, the caller (the context menu "Run Another Copy in iMux") reaches here to start another copy only when explicitly asked to.
    @discardableResult
    public func run(entryID: UUID) async -> LaunchOutcome? {
        // Do not start a second copy while the same one is launching or was just launched and not yet recognized by a scan (see the comment on `launching`).
        guard let entry = store.document.entry(id: entryID), !launching.contains(entryID) else { return nil }
        guard !pendingLaunches.contains(entryID) else {
            session.model.setNotice(L10n.tr("“\(entry.command)” was just started; it shows as running within a few seconds.", comment: "Notice"))
            return nil
        }
        guard !entry.needsCompletion else {
            presentEditor(entryID: entryID)
            return nil
        }
        guard IMuxSession.isDirectory(entry.cwd) else {
            let reason = L10n.tr("Folder not found: \(entry.cwd)", comment: "Launch failure")
            session.model.setNotice(reason)
            presentEditor(entryID: entryID)
            return .failed(reason)
        }
        // Put it back into the command's origin session, not the currently selected one (owner decision, 2026-10-24: with `api` selected, running ngrok put ngrok into
        // `api`'s second window). With no origin (added manually, external terminal), open a new session named after the command.
        var origin: (session: String, window: String)?
        if case .tmux(let originSession, let originWindow) = entry.origin { origin = (originSession, originWindow) }
        let item = LaunchItem(entryID: entry.id, command: entry.command, cwd: entry.cwd,
                              windowName: entry.title ?? LaunchPlanner.windowName(for: entry.command),
                              session: origin?.session, reuseWindowName: origin?.window)
        launching.insert(entryID)
        defer { launching.remove(entryID) }
        let outcome = await session.bootstrapAndLaunch([item])[entry.id]
        if let outcome { noteLaunched([entry.id: outcome]) }
        switch outcome {
        case .launched(let windowID):
            // Running from the Runbook / port view: return to the terminal before switching, otherwise the switch is not visible.
            session.showTerminal()
            await focus(windowID: windowID)
        case .failed(let reason): session.model.setNotice(reason)
        case nil: break
        }
        return outcome
    }

    /// Already running in tmux: switch to the window it is in (spec §7.1). When the window was renamed and cannot be matched, fall back to switching to that session.
    public func switchTo(sessionName: String, window: String?) async {
        guard let snapshot = session.model.snapshot,
              let target = snapshot.sessions.first(where: { $0.name == sessionName }) else {
            session.model.setNotice(L10n.tr("Session “\(sessionName)” not found", comment: "Notice"))
            return
        }
        session.showTerminal()
        session.reveal(sessionID: target.sessionID)
        if let windowID = snapshot.windows
            .first(where: { $0.sessionID == target.sessionID && $0.name == window })?.windowID {
            try? await session.select(windowID: windowID)
        }
    }

    /// The edit sheet's "Save" (↩) and "Save and Run" (⌘↩).
    public func commitEditor(andRun: Bool) async {
        guard let editor, let id = editor.save(into: store, now: now()) else { return }
        self.editor = nil
        if andRun { await run(entryID: id) }
    }

    /// Across sessions, write the session half as a pair first and then start the episode — the whole path is in `IMuxSession.show(windowID:)`.
    private func focus(windowID: String) async {
        await session.show(windowID: windowID)
    }

    /// ⇧⌘K. Does not open while the edit or launch sheet is open: only one overlay is allowed at a time.
    public func toggleQuickLaunch() {
        if quickLaunch != nil {
            quickLaunch = nil
            return
        }
        guard !isShowingSheet else { return }
        let store = self.store
        quickLaunch = QuickLaunchModel(document: { store.document })
    }

    public func closeQuickLaunch() {
        if quickLaunch != nil { quickLaunch = nil }
    }

    /// Return or click on a row in the overlay: close the overlay first and then execute — after running, focus must land on the new window, and the overlay must not be in the way.
    public func activate(_ row: CommandCatalog.Row) async {
        closeQuickLaunch()
        await perform(row.action, entryID: row.id)
    }

    /// ⌘P in the overlay. After pinning, this row moves to another column and the selection follows it.
    public func togglePinSelection() {
        guard let model = quickLaunch, let row = model.selectedRow else { return }
        togglePin(row.id)
        model.select(row.id)
    }

    /// The menu bar "Commands" menu. Quick launch from the menu only opens, never closes (whoever clicks the menu wants it opened).
    public func handleMenu(_ action: CommandMenuAction) {
        guard isMenuActionAvailable(action) else { return }
        switch action {
        case .quickLaunch:
            if quickLaunch == nil { toggleQuickLaunch() }
        case .addCommand:
            presentAdd()
        case .restartLost:
            closeQuickLaunch()
            presentLaunchSheet()
        case .showCommands:
            session.toggleRunbook()
        case .saveRunningAsProject:
            presentSaveRunningAsProject()
        case .settings:
            presentSettings()
        case .checkForUpdates:
            // No dialog: open "About iMux"; progress and results show in the version row.
            presentSettings(.about)
            updates.checkNow()
        }
    }

    /// When a sheet is already open, the menu does not open a second one (only one overlay at a time). The panel is not an overlay and can be toggled at any time.
    public func isMenuActionAvailable(_ action: CommandMenuAction) -> Bool {
        switch action {
        case .showCommands: return true
        case .settings: return !isShowingSheet || settings != nil
        case .checkForUpdates:
            // Clickable while a check is in progress: it only brings "About iMux" to the front to see progress.
            return updates.isEnabled && (!isShowingSheet || settings != nil)
        case .quickLaunch, .addCommand: return !isShowingSheet
        case .restartLost: return !isShowingSheet && offer != nil
        case .saveRunningAsProject: return !isShowingSheet && !store.document.runningProjectItems().isEmpty
        }
    }
}
