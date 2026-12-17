import CommandBook
import Foundation

/// The Runbook's "auto backup" (spec 2026-10-18-imux-runbook-auto-backup-design): trigger, clear, restore.
/// No timer and no process: updates hang only on the existing snapshot landing, the observer scan, quitting, and the "server is about to go" spots (spec §4).
extension CommandBookCoordinator {
    /// iMux's own temporary sessions are not included in the backup.
    static let backupExcludedSessions: Set<String> = [TmuxUpgradeCommand.sessionName]

    /// tmux's sessions right now, in sidebar order; the commands are left for `refreshedBackup` to fill in from the scan results.
    /// nil when not connected and the server is unknown: the model is then empty or stale and must not be used to overwrite the backup.
    var liveBackupSessions: [BackupSession]? {
        let model = session.model
        guard session.isConnected, session.serverIdentity != nil, let snapshot = model.snapshot else { return nil }
        return model.sessions.filter { !Self.backupExcludedSessions.contains($0.name) }.map { info in
            BackupSession(name: info.name, path: info.path, windows: snapshot.windows(inSession: info.sessionID).map { window in
                BackupWindow(name: window.name,
                             cwd: model.activePane(inWindow: window.windowID)?.currentPath ?? info.path)
            })
        }
    }

    /// Updates the backup from tmux and the scan results right now. When the content is unchanged `store.update` does not write (so nothing hits disk).
    func refreshBackup() {
        guard let live = liveBackupSessions, let server = session.serverIdentity else { return }
        let at = now()
        store.update { document in
            if let next = document.refreshedBackup(live: live, server: server, now: at) { document.autoBackup = next }
        }
    }

    /// The server may be about to go (upgrading tmux, confirming a server restart), or iMux is about to quit: write to disk immediately after updating, without waiting for the 1-second coalesced write.
    func saveBackupNow() {
        refreshBackup()
        store.flush()
    }

    /// Attach the trigger points (called by `start()`).
    func startAutoBackup() {
        session.onSnapshotApplied = { [weak self] in self?.refreshBackup() }
        session.saveBackupNow = { [weak self] in self?.saveBackupNow() }
        observer.afterScan = { [weak self] in self?.refreshBackup() }
        startConnectionTracking()
    }

    func stopAutoBackup() {
        session.onSnapshotApplied = nil
        session.saveBackupNow = nil
        observer.afterScan = nil
        stopConnectionTracking()
    }

    /// The ones that can be restored: those with no same-named session in tmux right now.
    public var restorableBackupSessions: [BackupSession] {
        store.document.restorableBackupSessions(existing: Set(session.model.sessions.map(\.name)))
    }

    /// Whether the recovery page offers "restore from auto backup": when there is no session (the server is gone) or the connection dropped (most likely the server was killed),
    /// offer it if the backup has anything. When disconnected the model is already empty, so the count here is all sessions in the backup; the exact count is known only after reconnecting.
    var offersBackupRestoreOnRecoveryPage: Bool {
        switch session.model.status {
        case .noSessions, .failed: return !restorableBackupSessions.isEmpty
        default: return false
        }
    }

    /// The button on the recovery page. When disconnected, reconnect first: disconnected does not mean the server is gone (a command timeout also disconnects),
    /// and without reconnecting we do not know which sessions still exist, so rebuilding everything from the backup would collide with same-named sessions. After reconnecting, plan against the sessions as they are then.
    func restoreBackupFromRecoveryPage() async {
        if case .failed = session.model.status { await session.reconnect() }
        presentBackupRestore(includingLost: true)
    }

    /// The restore entry on the recovery page, at most one (owner decision, 2026-10-24). Previously "Restart the N That Were Running" and "Restore from auto backup" sat side by side,
    /// yet the backup's list already holds the command each window was running — the two buttons said the same thing. With a backup, give only "Restore the Last Sessions"
    /// (the list gets the lost commands the backup did not cover added); only without a backup give "Restart the Commands That Were Running".
    enum RecoveryRestore: Equatable {
        case sessions(Int)
        case commands(Int)
    }

    var recoveryRestore: RecoveryRestore? {
        if offersBackupRestoreOnRecoveryPage { return .sessions(restorableBackupSessions.count) }
        if let lost = recoveryOffer { return .commands(lost.items.count) }
        return nil
    }

    func performRecoveryRestore() async {
        switch recoveryRestore {
        case .sessions: await restoreBackupFromRecoveryPage()
        case .commands: presentLaunchSheet()
        case nil: break
        }
    }

    /// "Restore": first show the launch panel with the list (the same panel as the restart offer and launching a group).
    /// `includingLost`: after the recovery page merged this into one button, commands lost with the terminal and absent from the backup are also put in the same list.
    public func presentBackupRestore(includingLost: Bool = false) {
        guard !isShowingSheet else { return }
        let existing = Set(session.model.sessions.map(\.name))
        guard let result = store.document.backupLaunchOffer(existing: existing, now: now(), pending: pendingLaunches) else {
            session.model.setNotice(L10n.tr("All sessions in the auto backup are open", comment: "Notice"))
            return
        }
        var restore = result.offer
        if includingLost, let lost = offer {
            let listed = Set(restore.items.map(\.entryID))
            let extra = lost.items.filter { !listed.contains($0.entryID) }
            if !extra.isEmpty {
                restore = RestartOffer(items: restore.items + extra, headline: restore.headline,
                                       staleNote: restore.staleNote, newestLossAt: restore.newestLossAt)
            }
        }
        closeQuickLaunch()
        launchSheet = LaunchSheetModel(offer: restore, existingSessions: existing, alreadyRunning: result.running,
                                       onIgnore: includingLost ? { [weak self] in self?.forgetLost($0) } : nil,
                                       onLaunched: { [weak self] in self?.noteLaunched($0) })
    }

    /// "Clear auto backup": undoable, no confirmation dialog (same as deleting a group). Sessions still present right now are re-recorded immediately —
    /// auto backup stays always on, and what clearing drops is the ones not in tmux (spec §3).
    public func clearAutoBackup() {
        var undo: CommandBookUndo?
        store.update { undo = $0.clearAutoBackup() }
        guard let undo else { return }
        pushUndo(undo)
        refreshBackup()
        session.model.setNotice(L10n.tr("Cleared the auto backup. Open sessions keep being backed up. \(Self.undoHint)", comment: "Notice"))
    }
}
