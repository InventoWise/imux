import CommandBook
import AppKit

/// Organizing: hide, "Stop Collecting" rules, undo, groups (spec §5.1 ③, §5.3, §7.2, §8.5).
/// No undoable operation shows a confirmation dialog (HIG); instead give a notice and push onto the undo stack.
extension CommandBookCoordinator {
    static let undoLimit = 20
    /// ⌘Z takes effect only when the command panel is open and focus is not in the terminal or a text input (`CommandPanelKeys`), so the notice leans on the panel's
    /// undo button and does not say "press ⌘Z", which does not always hold.
    static var undoHint: String { L10n.tr("Undo from the command panel (or press ⌘Z while it is open)", comment: "Undo hint appended to notices") }

    public var canUndo: Bool { !undoStack.isEmpty }

    /// A sheet is open. Only one overlay is allowed at a time: no overlay or other sheet opens now.
    var isShowingSheet: Bool {
        editor != nil || launchSheet != nil || projectEditor != nil || settings != nil
            || shellUpdatePrompt != nil
    }

    public func hide(_ id: UUID) {
        var undo: CommandBookUndo?
        store.update { undo = $0.hide(id) }
        guard let undo else { return }
        pushUndo(undo)
        let command = store.document.entry(id: id)?.command ?? ""
        session.model.setNotice(L10n.tr("Hid “\(command)”. \(Self.undoHint), or restore it under Hidden in the command panel.", comment: "Notice"))
    }

    /// Restore. The "hide" of this entry on the stack is voided with it: otherwise undoing after the restore would insert it back at its original position as pinned.
    public func unhide(_ id: UUID) {
        store.update { $0.unhide(id) }
        undoStack.removeAll { if case .hide(let entryID, _) = $0 { entryID == id } else { false } }
    }

    /// "Stop collecting this kind": add a rule (an interpreter matches the whole command, anything else matches the program name) and hide the clicked entry —
    /// a rule only governs future observations; without hiding, the user would see no change after clicking.
    public func stopCollecting(entryID: UUID) {
        guard let entry = store.document.entry(id: entryID) else { return }
        // Build the rule by the observation key: the ledger matches the observed commands against it. For an edited or run entry, `command` is text the user changed,
        // and a rule built from it would never match.
        let suggestion = HideRule.suggestion(for: entry.observed.command)
        let at = now()
        store.update { _ = $0.addRule(suggestion.kind, value: suggestion.value, now: at) }
        hide(entryID)
        let label = HideRule(id: UUID(), kind: suggestion.kind, value: suggestion.value, createdAt: at).label
        session.model.setNotice(L10n.tr("\(label). This command is hidden (\(Self.undoHint)); remove the rule under Not Collected in the command panel.", comment: "Notice"))
    }

    public func removeRule(_ id: UUID) {
        var undo: CommandBookUndo?
        store.update { undo = $0.removeRule(id) }
        guard let undo else { return }
        pushUndo(undo)
        session.model.setNotice(L10n.tr("Rule removed. \(Self.undoHint)", comment: "Notice"))
    }

    public func deleteProject(_ id: UUID) {
        let name = store.document.project(id: id)?.name ?? ""
        var undo: CommandBookUndo?
        store.update { undo = $0.deleteProject(id) }
        guard let undo else { return }
        pushUndo(undo)
        session.model.setNotice(L10n.tr("Deleted project “\(name)”. \(Self.undoHint)", comment: "Notice"))
    }

    public func undo() {
        guard let last = undoStack.popLast() else { return }
        store.update { $0.undo(last) }
        session.model.setNotice(L10n.tr("Undone", comment: "Notice"))
    }

    func pushUndo(_ action: CommandBookUndo) {
        undoStack.append(action)
        if undoStack.count > Self.undoLimit { undoStack.removeFirst(undoStack.count - Self.undoLimit) }
    }

    // MARK: - Groups

    public func presentNewProject(items: [ProjectItem]) {
        guard !isShowingSheet else { return }
        closeQuickLaunch()
        let store = self.store
        projectEditor = .creating(items: items, document: { store.document })
    }

    /// "Save the running ones as a group…" (spec §7.2: the most common way to create one).
    public func presentSaveRunningAsProject() {
        presentNewProject(items: store.document.runningProjectItems())
    }

    public func presentProjectEditor(projectID: UUID) {
        guard !isShowingSheet, let project = store.document.project(id: projectID) else { return }
        closeQuickLaunch()
        let store = self.store
        projectEditor = .editing(project, document: { store.document })
    }

    public func commitProjectEditor() {
        guard let projectEditor, projectEditor.save(into: store, now: now()) != nil else { return }
        self.projectEditor = nil
    }

    /// Row menu "Add to Group ▸".
    public func addToProject(_ projectID: UUID, entryID: UUID) {
        guard let name = store.document.project(id: projectID)?.name else { return }
        let at = now()
        store.update { $0.addToProject(projectID, entryID: entryID, now: at) }
        session.model.setNotice(L10n.tr("Added to project “\(name)”", comment: "Notice"))
    }

    /// Row menu "Remove from "X"". Does not go on the undo stack: "add to the target group" again brings it back.
    public func removeFromProject(_ projectID: UUID, entryID: UUID) {
        guard let name = store.document.project(id: projectID)?.name else { return }
        let at = now()
        store.update { $0.removeFromProject(projectID, entryID: entryID, now: at) }
        session.model.setNotice(L10n.tr("Removed from “\(name)”", comment: "Notice"))
    }

    /// Launch a group: first show the launch sheet so the user can see the list (spec §7.2: batch operations show a list first and never auto-execute).
    public func presentProjectLaunch(projectID: UUID) {
        guard !isShowingSheet else { return }
        guard let result = store.document.launchOffer(for: projectID) else {
            let name = store.document.project(id: projectID)?.name ?? ""
            session.model.setNotice(L10n.tr("Project “\(name)” has no commands to start", comment: "Notice"))
            return
        }
        closeQuickLaunch()
        launchSheet = LaunchSheetModel(offer: result.offer,
                                       existingSessions: Set(session.model.sessions.map(\.name)),
                                       alreadyRunning: result.running.union(pendingLaunches.intersection(result.offer.items.map(\.entryID))),
                                       onLaunched: { [weak self] in self?.noteLaunched($0) })
    }

    // MARK: - Runbook view

    /// Open the Runbook view ("Manage…" in the ⇧⌘K footer). Close the overlay first: only one overlay at a time.
    public func showRunbook() {
        closeQuickLaunch()
        session.openRunbook()
    }

    /// Called once when a drag ends (during the drag only temporary values in the view change; nothing is written to disk).
    public func setSidebarWidth(_ width: CGFloat) {
        let clamped = IMuxMetric.clampSidebarWidth(width)
        guard clamped != sidebarWidth else { return }
        sidebarWidth = clamped
        panelDefaults?.set(Double(clamped), forKey: Self.sidebarWidthKey)
    }
}
