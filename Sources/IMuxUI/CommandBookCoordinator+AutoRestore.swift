import CommandBook
import Foundation

/// Automatic restore after the server is gone (spec 2026-10-18-imux-runbook-auto-backup-design §5.0, options B + C):
/// - "Connected → Disconnected": reconnect automatically once (disconnected does not mean the server is gone; that is known only after reconnecting);
/// - No sessions (after reconnecting, or none at launch): rebuild the structure from the backup, opening only shells and running no commands;
///   the commands are listed by the "lost with the terminal" card and run only when the user clicks (the `RestartOffer` principle: never auto-execute);
/// - The user confirmed a server restart in iMux (`serverRestartRequested`): restore the commands too.
extension CommandBookCoordinator {
    /// Tracks the connection state (`withObservationTracking` reports only once, so re-register after each report, same as `CommandObserver.trackSnapshot`).
    func startConnectionTracking() {
        guard !tracksConnection else { return }
        tracksConnection = true
        lastConnectionStatus = session.model.status
        trackConnection()
    }

    func stopConnectionTracking() { tracksConnection = false }

    private func trackConnection() {
        guard tracksConnection else { return }
        let status = withObservationTracking { session.model.status } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.trackConnection() }
        }
        let previous = lastConnectionStatus
        lastConnectionStatus = status
        guard status != previous else { return }
        switch status {
        case .failed:
            // Try only once, right after the disconnect; if the reconnect itself fails (connecting → failed) do not try again, so we do not spin on a frozen server.
            if case .connected = previous { Task { await session.reconnect() } }
        case .noSessions:
            Task { await autoRestore() }
        default:
            break
        }
    }

    /// Auto restore from the backup when there are no sessions. Each backup is tried only once (`autoRestoredBackupAt`).
    func autoRestore() async {
        let restartRequested = session.serverRestartRequested
        session.serverRestartRequested = false
        let document = store.document
        guard case .noSessions = session.model.status, !document.autoBackup.isEmpty,
              restartRequested || document.autoRestoreEligible,
              autoRestoredBackupAt != document.autoBackup.updatedAt else { return }
        autoRestoredBackupAt = document.autoBackup.updatedAt
        let existing = Set(session.model.sessions.map(\.name))
        let items = document.backupRestoreItems(existing: existing, includeCommands: restartRequested, runnableOnly: true)
        let hadCommands = document.restorableBackupSessions(existing: existing)
            .contains { $0.windows.contains { !$0.commands.isEmpty } }
        guard !items.isEmpty else { return }
        let offer = RestartOffer(items: items, headline: "", staleNote: nil, newestLossAt: now())
        let launch = LaunchPlanner.items(from: offer, selected: Set(items.map(\.entryID)))
        let outcomes = await session.bootstrapAndLaunch(launch)
        noteLaunched(outcomes)
        let sessions = Set(items.compactMap(\.session)).count
        let failed = outcomes.values.filter { if case .failed = $0 { true } else { false } }.count
        session.model.setNotice(Self.autoRestoreNotice(sessions: sessions, failed: failed,
                                                       ranCommands: restartRequested, hadCommands: hadCommands))
    }

    static func autoRestoreNotice(sessions: Int, failed: Int, ranCommands: Bool, hadCommands: Bool) -> String {
        if failed > 0 {
            return L10n.tr("Restored sessions from the auto backup, but \(failed) windows couldn't be created. See Runbook ▸ Auto Backup.", comment: "Notice after automatic restore")
        }
        if ranCommands {
            return L10n.tr("Restored \(sessions) sessions and their commands from the auto backup.", comment: "Notice after automatic restore")
        }
        return hadCommands
            ? L10n.tr("Restored \(sessions) sessions from the auto backup. The commands that were running can be restarted from the card in the sidebar.", comment: "Notice after automatic restore; commands were not started automatically")
            : L10n.tr("Restored \(sessions) sessions from the auto backup.", comment: "Notice after automatic restore")
    }
}
