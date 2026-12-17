import Foundation

/// Restart offer (spec §7.3): the "lost with the terminal" list − entries running now, de-duplicated by entry.
/// Same style as `RecoveryPrompt`: input is state, output is wording and executable actions; never executed automatically.
public struct RestartOffer: Equatable, Sendable {
    public struct Item: Equatable, Sendable, Identifiable {
        public let entryID: UUID
        public let command: String
        public let cwd: String
        /// Name of the original session to return to; nil means an external source, open a new session named after the command
        /// (spec 2026-10-24-imux-one-command-one-session-design).
        public let session: String?
        public let window: String?
        public let needsCompletion: Bool
        /// Starting directory when a session must be created (the original `#{session_path}` when restoring from the auto backup); nil = use `cwd`.
        public let sessionPath: String?
        /// The name the user gave the entry (`CommandEntry.title`); nil = none, `displayName` is derived from the command.
        public let title: String?
        /// From the auto backup: rebuild as it was (if the target session exists, add a window to it), see `LaunchItem.restoresLayout`.
        public let restoresLayout: Bool
        public var id: UUID { entryID }
        /// Open a window only, type no command (a window without commands in the auto backup).
        public var isShellOnly: Bool { command.isEmpty }
        /// First line of each panel row (owner decision, 2026-10-24): an absolute path at the start of a long command would push the real program and arguments out,
        /// so write a name that can be understood at a glance first, derived the same way as the runbook.
        public var displayName: String {
            if let title = title?.trimmingCharacters(in: .whitespaces), !title.isEmpty { return title }
            return CommandNaming.displayName(command: command)
        }

        public init(entryID: UUID, command: String, cwd: String, session: String?, window: String?,
                    needsCompletion: Bool, sessionPath: String? = nil, title: String? = nil,
                    restoresLayout: Bool = false) {
            self.entryID = entryID; self.command = command; self.cwd = cwd
            self.session = session; self.window = window; self.needsCompletion = needsCompletion
            self.sessionPath = sessionPath; self.title = title; self.restoresLayout = restoresLayout
        }
    }

    public let items: [Item]
    public let headline: String
    public let staleNote: String?
    public let newestLossAt: Date

    /// If the last sighting is older than this, iMux wasn't watching during that time and the offer may be stale.
    public static let staleThreshold: TimeInterval = 3_600

    public init(items: [Item], headline: String, staleNote: String?, newestLossAt: Date) {
        self.items = items; self.headline = headline
        self.staleNote = staleNote; self.newestLossAt = newestLossAt
    }

    /// - Parameter excluding: entries just launched whose next scan round hasn't recognized them yet (`RecentLaunches`), also treated as running.
    public static func make(from document: CommandBookDocument, now: Date,
                            excluding pending: Set<UUID> = []) -> RestartOffer? {
        let running = document.running.activeEntryIDs.union(pending)
        var seen = Set<UUID>()
        var records: [RunRecord] = []
        var items: [Item] = []
        let ordered = document.running.lost.sorted {
            ($0.lostAt ?? .distantPast) < ($1.lostAt ?? .distantPast)
        }
        for record in ordered {
            // Hidden entries are not in the restart offer (spec §5.3).
            guard !running.contains(record.entryID), !document.isHidden(record.entryID),
                  seen.insert(record.entryID).inserted,
                  let entry = document.entry(id: record.entryID) else { continue }
            records.append(record)
            items.append(Item(entryID: entry.id, command: entry.command, cwd: entry.cwd,
                              session: record.session, window: record.window,
                              needsCompletion: entry.needsCompletion, title: entry.title))
        }
        guard !items.isEmpty, let newest = records.compactMap(\.lostAt).max() else { return nil }
        return RestartOffer(items: items, headline: headline(records),
                            staleNote: staleNote(records, now: now), newestLossAt: newest)
    }

    /// The banner only appears for a loss newer than the last dismissal.
    public func showsBanner(dismissedAt: Date?) -> Bool {
        newestLossAt > (dismissedAt ?? .distantPast)
    }

    static func headline(_ records: [RunRecord]) -> String {
        let count = records.count
        let reasons = Set(records.compactMap(\.lostReason))
        // Neutral declarative sentences (owner decision, 2026-10-16): the subject is the command, state the result and cause, avoid colloquial phrasing like "stopped together".
        if reasons == [.reboot] {
            return L10n.tr("\(count) commands stopped by a system restart", comment: "Restart card headline")
        }
        if reasons == [.tmux] {
            return L10n.tr("\(count) commands stopped when tmux exited", comment: "Restart card headline")
        }
        let terminals = Set(records.map(\.terminal))
        if reasons == [.terminal], terminals.count == 1, let name = terminals.first ?? nil {
            return L10n.tr("\(count) commands stopped when \(name) quit",
                           comment: "Restart card headline; the second argument is a terminal app name")
        }
        return L10n.tr("\(count) commands stopped when the terminal closed", comment: "Restart card headline")
    }

    /// Only says how long ago (owner decision, 2026-10-16). Truncated to whole hours / days, not the system's relative time format:
    /// it rounds, and in Chinese it also drops the space between the number and the unit, inconsistent with other times in the UI.
    static func staleNote(_ records: [RunRecord], now: Date) -> String? {
        guard let seen = records.compactMap(\.lastSeenAt).max() else { return nil }
        return ageNote(since: seen, now: now)
    }

    /// Only past `staleThreshold` is "N hours ago / N days ago" written. The auto backup's launch panel uses it too.
    static func ageNote(since seen: Date, now: Date) -> String? {
        let age = now.timeIntervalSince(seen)
        guard age > staleThreshold else { return nil }
        if age < 86_400 {
            let hours = Int(age / 3_600)
            return L10n.tr("\(hours) hours ago", comment: "When the commands were last seen running")
        }
        let days = Int(age / 86_400)
        return L10n.tr("\(days) days ago", comment: "When the commands were last seen running")
    }
}
