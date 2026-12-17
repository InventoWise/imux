import Foundation

/// System group "Auto Backup" at the top of the Runbook (spec 2026-10-18-imux-runbook-auto-backup-design):
/// the tmux session / window structure and the commands running at that time, used to restore after the server is gone.
/// A separate field rather than inside `projects`: see spec §2 for why.
public struct SessionBackup: Codable, Equatable, Sendable {
    /// The tmux server that wrote this batch (`#{pid}:#{start_time}`); nil = empty or just cleared.
    public var server: String?
    /// When the content last changed.
    public var updatedAt: Date?
    public var sessions: [BackupSession]

    public init(server: String? = nil, updatedAt: Date? = nil, sessions: [BackupSession] = []) {
        self.server = server; self.updatedAt = updatedAt; self.sessions = sessions
    }

    public var isEmpty: Bool { sessions.isEmpty }
}

public struct BackupSession: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    /// `#{session_path}`: used by `new-session -c` on restore so the sidebar grouping matches what it was.
    public var path: String
    public var windows: [BackupWindow]
    /// No session of that name in the server now: the whole session waits to be restored or cleared (spec §3 item 3).
    public var carried: Bool
    public var id: String { name }

    public init(name: String, path: String, windows: [BackupWindow], carried: Bool = false) {
        self.name = name; self.path = path; self.windows = windows; self.carried = carried
    }

    private enum CodingKeys: String, CodingKey { case name, path, windows, carried }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        path = try container.decode(String.self, forKey: .path)
        windows = try container.decode([BackupWindow].self, forKey: .windows)
        carried = try container.decodeIfPresent(Bool.self, forKey: .carried) ?? false
    }
}

public struct BackupWindow: Codable, Equatable, Sendable {
    public var name: String
    /// Active pane's directory (`#{pane_current_path}`).
    public var cwd: String
    /// Entries that ran in this window, in the order they started. Stores ids, not text: restore follows the entry as it looks now.
    public var commands: [UUID]
    /// A session of that name exists now but without this window: waits to be restored into that session or cleared (spec §3 item 4).
    /// Partial restores, the restart card creating the session under its original name first, and tmux default names (`0`, `1`) colliding with the new server's sessions all end up here.
    public var carried: Bool

    public init(name: String, cwd: String, commands: [UUID] = [], carried: Bool = false) {
        self.name = name; self.cwd = cwd; self.commands = commands; self.carried = carried
    }

    private enum CodingKeys: String, CodingKey { case name, cwd, commands, carried }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        cwd = try container.decode(String.self, forKey: .cwd)
        commands = try container.decodeIfPresent([UUID].self, forKey: .commands) ?? []
        carried = try container.decodeIfPresent(Bool.self, forKey: .carried) ?? false
    }
}

extension CommandBookDocument {
    /// Computes the new backup from tmux's current sessions. nil = no change needed (same content, or no session at all right now).
    ///
    /// "Not yet restored" is kept per window, not per session: a same-named session being present doesn't mean all its original windows are back.
    /// - Backup written by another server, or that session / window already marked carried: those missing now are kept and marked carried;
    /// - Same server, not marked carried: missing now means the user closed it, so delete it.
    /// Windows are matched by name one by one (same names by count: 3 `zsh` before, 1 now, keeps 2).
    ///
    /// - Parameter live: current sessions in sidebar order; `commands` is left empty, filled here from `running.activeRuns`.
    /// - Parameter server: identity of the current server (`#{pid}:#{start_time}`).
    public func refreshedBackup(live: [BackupSession], server: String, now: Date) -> SessionBackup? {
        // Empty snapshots don't overwrite (spec §3 item 1): closing the last session is indistinguishable from the server being killed.
        guard !live.isEmpty else { return nil }
        var sessions = live.map { session in
            var session = session
            session.carried = false
            session.windows = session.windows.map { BackupWindow(name: $0.name, cwd: $0.cwd) }
            return session
        }
        var seen = Set<UUID>()
        for run in running.activeRuns.sorted(by: { $0.run.startedAt < $1.run.startedAt }) {
            guard let sessionName = run.session, let windowName = run.window,
                  let entry = entry(id: run.entryID), backupAdmits(entry), !seen.contains(entry.id),
                  let s = sessions.firstIndex(where: { $0.name == sessionName }),
                  let w = sessions[s].windows.firstIndex(where: { $0.name == windowName }) else { continue }
            seen.insert(entry.id)
            sessions[s].windows[w].commands.append(entry.id)
        }
        let serverChanged = autoBackup.server != server
        var previous = Dictionary(autoBackup.sessions.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for index in sessions.indices {
            guard let before = previous.removeValue(forKey: sessions[index].name) else { continue }
            let keepAll = serverChanged || before.carried
            sessions[index].windows += Self.unmatched(before.windows, against: sessions[index].windows)
                .filter { keepAll || $0.carried }
                .map { Self.markedCarried($0) }
        }
        // Sessions not present now.
        let absent = autoBackup.sessions.compactMap { before -> BackupSession? in
            guard previous[before.name] != nil else { return nil }
            var session = before
            if !(serverChanged || before.carried) {
                // Closed within the same server: keep only the windows not yet restored (e.g. merged in through a name collision and closed before being restored).
                session.windows = before.windows.filter(\.carried)
                guard !session.windows.isEmpty else { return nil }
            }
            session.carried = true
            return session
        }
        var next = SessionBackup(server: server, updatedAt: autoBackup.updatedAt, sessions: sessions + absent)
        guard next != autoBackup else { return nil }
        next.updatedAt = now
        return next
    }

    /// Windows in `before` that don't match anything in `live`, matched by name one by one (same names by count), keeping the original order.
    static func unmatched(_ before: [BackupWindow], against live: [BackupWindow]) -> [BackupWindow] {
        var available = Dictionary(live.map { ($0.name, 1) }, uniquingKeysWith: +)
        return before.filter { window in
            guard let count = available[window.name], count > 0 else { return true }
            available[window.name] = count - 1
            return false
        }
    }

    static func markedCarried(_ window: BackupWindow) -> BackupWindow {
        var window = window
        window.carried = true
        return window
    }

    /// Hidden and destructive (`AdmissionPolicy.isDestructive`) entries don't go into the backup and aren't restored from it.
    func backupAdmits(_ entry: CommandEntry) -> Bool {
        !isHidden(entry.id) && !AdmissionPolicy.isDestructive(Self.firstMember(of: entry.command))
    }

    /// Clears it and returns undo info. Returns nil if already empty.
    @discardableResult
    public mutating func clearAutoBackup() -> CommandBookUndo? {
        guard !autoBackup.isEmpty else { return nil }
        let previous = autoBackup
        autoBackup = SessionBackup()
        return .clearAutoBackup(previous)
    }

    /// Restorable: a session with no same-named session in tmux now counts whole; if the same name exists, only its windows marked carried count.
    /// Returned sessions contain only restorable windows; a session with none is left out.
    public func restorableBackupSessions(existing: Set<String>) -> [BackupSession] {
        autoBackup.sessions.compactMap { session in
            var session = session
            if existing.contains(session.name) { session.windows = session.windows.filter(\.carried) }
            return session.windows.isEmpty ? nil : session
        }
    }

    /// Backup → launch list (spec §5). For restorable windows see `restorableBackupSessions`: if the same-named session already exists,
    /// only the windows it lacks are added back; a window with commands gets one row per command, a window without gets one shell row (`command` empty).
    /// Returns nil when nothing is launchable.
    /// - Parameter pending: entries just launched that the scan hasn't recognized yet (`RecentLaunches`), marked like running ones.
    /// - Parameter makeID: id for shell rows (used only in this one panel, not persisted).
    public func backupLaunchOffer(existing: Set<String>, now: Date, pending: Set<UUID> = [],
                                  makeID: () -> UUID = UUID.init) -> (offer: RestartOffer, running: Set<UUID>)? {
        let items = backupRestoreItems(existing: existing, includeCommands: true, makeID: makeID)
        guard !items.isEmpty else { return nil }
        let runningIDs = running.activeEntryIDs.union(pending).intersection(items.map(\.entryID))
        let updated = autoBackup.updatedAt ?? now
        let offer = RestartOffer(items: items,
                                 headline: L10n.tr("Restore sessions from the auto backup", comment: "Launch sheet title"),
                                 staleNote: RestartOffer.ageNote(since: updated, now: now),
                                 newestLossAt: updated)
        return (offer, runningIDs)
    }

    /// Items to launch on restore. When `includeCommands` is false only the structure is built: one shell row per restorable window,
    /// using the window's own directory (auto-restore B, spec §5.0: commands are left to the "lost with the terminal" card, run only when the user clicks).
    /// `runnableOnly`: when launching directly without the panel (auto-restore C), drop commands that need completion; they can't start,
    /// and their windows are still created as shells rather than dropped entirely.
    public func backupRestoreItems(existing: Set<String>, includeCommands: Bool, runnableOnly: Bool = false,
                                   makeID: () -> UUID = UUID.init) -> [RestartOffer.Item] {
        var items: [RestartOffer.Item] = []
        var seen = Set<UUID>()
        for session in restorableBackupSessions(existing: existing) {
            for window in session.windows {
                let entries = includeCommands
                    ? window.commands.compactMap { entry(id: $0) }
                        .filter { backupAdmits($0) && !(runnableOnly && $0.needsCompletion) && seen.insert($0.id).inserted }
                    : []
                if entries.isEmpty {
                    items.append(RestartOffer.Item(entryID: makeID(), command: "", cwd: window.cwd,
                                                   session: session.name, window: window.name,
                                                   needsCompletion: false, sessionPath: session.path,
                                                   restoresLayout: true))
                }
                for entry in entries {
                    items.append(RestartOffer.Item(entryID: entry.id, command: entry.command, cwd: entry.cwd,
                                                   session: session.name, window: window.name,
                                                   needsCompletion: entry.needsCompletion,
                                                   sessionPath: session.path, title: entry.title,
                                                   restoresLayout: true))
                }
            }
        }
        return items
    }

    /// On disconnect / launch with no sessions: whether to rebuild the structure from the backup automatically (spec §5.0): only when ≥ 2 sessions belong to the previous server.
    /// With only 1 left the user may have closed the last one themselves (the server exits with it), which tmux can't tell apart from the server being killed.
    public var autoRestoreEligible: Bool {
        autoBackup.sessions.filter { !$0.carried }.count >= 2
    }
}
