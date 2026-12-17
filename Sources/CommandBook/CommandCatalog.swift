import Foundation

/// The ⇧⌘K quick-launch list (spec §8.2): columns, search, each row's status and Return action. Pure functions.
///
/// Search is a case-insensitive **substring** match, not fuzzy: same reason as `SessionSearch`; at a scale of tens to hundreds of entries,
/// fuzzy matching only makes people wonder "why is this ranked first".
public enum CommandCatalog {
    public enum Status: Equatable, Sendable {
        case idle
        case needsCompletion
        /// Runs in tmux. session and window record names, consistent with `RunRecord`.
        case runningInTmux(session: String, window: String?)
        /// Runs in a terminal outside iMux (Wave, iTerm2, etc.).
        case runningExternally(terminal: String?)
    }

    /// What Return does (spec §7.1, §8.2). The footer explains it live.
    public enum PrimaryAction: Equatable, Sendable {
        case run
        /// Already running in tmux: jump there, don't start another copy (almost every service collides on the port if started twice).
        case switchTo(session: String, window: String?)
        /// Running outside iMux: only says where it is; starting another copy requires explicitly asking through the right-click menu.
        case showWhere(terminal: String?)
        /// Needs completion: opens the edit sheet; can only run after it is completed.
        case complete

        public var footerLabel: String {
            switch self {
            case .run: L10n.tr("Run and switch to it", comment: "Quick launch footer action")
            case .switchTo: L10n.tr("Switch to the running window", comment: "Quick launch footer action")
            case .showWhere: L10n.tr("Show where it runs", comment: "Quick launch footer action")
            case .complete: L10n.tr("Complete and run", comment: "Quick launch footer action")
            }
        }
    }

    public struct Row: Equatable, Sendable, Identifiable {
        public let entry: CommandEntry
        public let isPinned: Bool
        public let status: Status
        /// Project name: last component of the working directory; the home directory is written as `~`.
        public let project: String
        public var id: UUID { entry.id }

        public init(entry: CommandEntry, isPinned: Bool, status: Status, project: String) {
            self.entry = entry; self.isPinned = isPinned; self.status = status; self.project = project
        }

        public var action: PrimaryAction {
            switch status {
            case .runningInTmux(let session, let window): .switchTo(session: session, window: window)
            case .runningExternally(let terminal): .showWhere(terminal: terminal)
            case .needsCompletion: .complete
            case .idle: .run
            }
        }
    }

    public struct Section: Equatable, Sendable, Identifiable {
        public enum Kind: String, Sendable { case pinned, recent }
        public let kind: Kind
        public let rows: [Row]
        public var id: String { kind.rawValue }
        public var title: String {
            kind == .pinned ? L10n.tr("Pinned", comment: "Quick launch section") : L10n.tr("Recently Run", comment: "Quick launch section")
        }
    }

    /// Pinned follow the user's order; the rest are sorted by last-seen time descending. With a query each column is first sorted by match position,
    /// keeping the in-column order within the same match position. Empty columns aren't returned. Hidden entries aren't here (see `hiddenRows`).
    public static func sections(_ document: CommandBookDocument, query: String, home: String) -> [Section] {
        let pinnedRows = document.pinned.filter { !document.isHidden($0) }
            .compactMap(document.entry(id:)).map { makeRow($0, document, home: home) }
        let recentRows = document.entries.filter { !document.isPinned($0.id) && !document.isHidden($0.id) }
            .sorted { ($0.lastSeenAt, $0.id.uuidString) > ($1.lastSeenAt, $1.id.uuidString) }
            .map { makeRow($0, document, home: home) }
        return [Section(kind: .pinned, rows: filter(pinnedRows, query: query)),
                Section(kind: .recent, rows: filter(recentRows, query: query))]
            .filter { !$0.rows.isEmpty }
    }

    /// The "Hidden" column in the command palette (spec §8.3): in the order they were hidden, with the same search support.
    public static func hiddenRows(_ document: CommandBookDocument, query: String, home: String) -> [Row] {
        filter(document.hidden.compactMap(document.entry(id:)).map { makeRow($0, document, home: home) },
               query: query)
    }

    static func makeRow(_ entry: CommandEntry, _ document: CommandBookDocument, home: String) -> Row {
        Row(entry: entry, isPinned: document.isPinned(entry.id), status: status(of: entry, in: document),
            project: project(of: entry.cwd, home: home))
    }

    /// One entry's row in the UI (the Runbook panel uses it too).
    public static func row(_ entry: CommandEntry, _ document: CommandBookDocument, home: String) -> Row {
        makeRow(entry, document, home: home)
    }

    private static func filter(_ rows: [Row], query: String) -> [Row] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return rows }
        return rows.enumerated()
            .compactMap { index, row in rank(row, needle: needle).map { ($0, index, row) } }
            .sorted { ($0.0, $0.1) < ($1.0, $1.1) }
            .map(\.2)
    }

    public static func project(of cwd: String, home: String) -> String {
        if cwd == home { return "~" }
        let last = (cwd as NSString).lastPathComponent
        return last.isEmpty ? cwd : last
    }

    /// The same entry may have several runs at once; one in tmux counts as "runs in tmux", and Return can switch straight to it.
    public static func status(of entry: CommandEntry, in document: CommandBookDocument) -> Status {
        let runs = document.running.activeRuns.filter { $0.entryID == entry.id }
        if let inTmux = runs.first(where: { $0.session != nil }), let session = inTmux.session {
            return .runningInTmux(session: session, window: inTmux.window)
        }
        if let outside = runs.first { return .runningExternally(terminal: outside.terminal) }
        return entry.needsCompletion ? .needsCompletion : .idle
    }

    /// Match position (spec §8.2): command (including name, display name) 0 > project name 1 > working directory, note 2 > session name 3. nil means no match.
    static func rank(_ row: Row, needle: String) -> Int? {
        var session: String?
        if case .tmux(let name, _) = row.entry.origin { session = name }
        let fields: [(String?, Int)] = [(row.entry.command, 0), (row.entry.title, 0), (row.displayName, 0), (row.project, 1),
                                        (row.entry.cwd, 2), (row.entry.note, 2), (session, 3)]
        return fields.filter { $0.0?.lowercased().contains(needle) == true }.map(\.1).min()
    }
}
