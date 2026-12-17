import Foundation

/// The runbook's three scopes and search (spec 2026-10-22-imux-runbook-scopes-design §3.1). Pure functions.
///
/// It used to group by "target group / directory group / the rest" (spec 2026-10-16 §2): 44 commands spread over 21 directories, 17 with only 1 command,
/// so group headers were about as many as rows, and the directory was more prominent than the command (measured 2026-10-22). Now it is organized by one dimension at a time:
/// "Projects" as cards per project, "Frequent" and "All" flat, with the directory demoted to a column.
public enum RunbookLayout {
    /// A project (a `CommandProject` in the data), or search results.
    public struct Group: Equatable, Sendable, Identifiable {
        public enum Kind: Equatable, Sendable {
            case project(UUID)
            case results
        }

        public let kind: Kind
        public let title: String
        public let rows: [CommandCatalog.Row]

        public init(kind: Kind, title: String, rows: [CommandCatalog.Row]) {
            self.kind = kind; self.title = title; self.rows = rows
        }

        public var id: String {
            switch kind {
            case .project(let id): "project:\(id.uuidString)"
            case .results: "results"
            }
        }

        public var runningCount: Int { rows.filter(\.isRunning).count }
        /// How many "Launch All" can start: those not running (needing completion counts too; the launch sheet lets people fill it in).
        public var idleCount: Int { rows.count - runningCount }
    }

    /// Sort column of the flat table. nil = the scope's default order.
    public enum SortKey: Equatable, Sendable { case name, project, lastSeen, runs }

    /// "Projects": in the order the user created them; within a group in the order arranged in the edit sheet; hidden ones don't appear. One entry may be in several projects.
    public static func projects(_ document: CommandBookDocument, home: String) -> [Group] {
        document.projects.map { project in
            let rows = project.items.compactMap { item in
                document.entry(id: item.entryID).flatMap { document.isHidden($0.id) ? nil : $0 }
            }.map { CommandCatalog.row($0, document, home: home) }
            return Group(kind: .project(project.id), title: project.name, rows: rows)
        }
    }

    /// "Frequent" (the default scope): pinned first (in pin order), then the rest by most recently seen.
    public static func frequent(_ document: CommandBookDocument, home: String) -> [CommandCatalog.Row] {
        let pinnedOrder = Dictionary(document.pinned.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return visible(document).filter { isFrequent($0, document) }
            .sorted { a, b in
                switch (pinnedOrder[a.id], pinnedOrder[b.id]) {
                case let (x?, y?): return x < y
                case (.some, nil): return true
                case (nil, .some): return false
                case (nil, nil): return recentFirst(a, b)
                }
            }
            .map { CommandCatalog.row($0, document, home: home) }
    }

    /// "All": everything not hidden, most recently seen first.
    public static func all(_ document: CommandBookDocument, home: String) -> [CommandCatalog.Row] {
        visible(document).sorted(by: recentFirst).map { CommandCatalog.row($0, document, home: home) }
    }

    /// Criteria for "Frequent": pinned, run more than once, added manually, running right now.
    /// Those run only once are mostly one-off ssh and the like, and live only in "All".
    static func isFrequent(_ entry: CommandEntry, _ document: CommandBookDocument) -> Bool {
        document.isPinned(entry.id) || entry.runCount >= 2 || entry.origin == .manual
            || document.running.activeRuns.contains { $0.entryID == entry.id }
    }

    /// Search: ignores the scope and searches everything (same as Finder searching "This Mac"). Reuses the match ranking of `CommandCatalog.rank`;
    /// when the project name matches, the project's entries count as matching at the "project name" level. An empty query returns nil.
    public static func results(_ document: CommandBookDocument, query: String, home: String) -> Group? {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return nil }
        let projectHits = Set(document.projects.filter { $0.name.lowercased().contains(needle) }
            .flatMap { $0.items.map(\.entryID) })
        let ranked = visible(document).sorted(by: recentFirst).enumerated().compactMap { index, entry -> (Int, Int, CommandCatalog.Row)? in
            let row = CommandCatalog.row(entry, document, home: home)
            let rank = [CommandCatalog.rank(row, needle: needle), projectHits.contains(entry.id) ? 1 : nil]
                .compactMap { $0 }.min()
            return rank.map { ($0, index, row) }
        }
        return Group(kind: .results, title: L10n.tr("Results", comment: "Runbook search results group"),
                     rows: ranked.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2))
    }

    /// Column-header sort. `key == nil` returns as is (the scope's default order). Ties keep the original order (stable).
    public static func sorted(_ rows: [CommandCatalog.Row], by key: SortKey?, ascending: Bool) -> [CommandCatalog.Row] {
        guard let key else { return rows }
        let indexed = Array(rows.enumerated())
        func compare(_ a: CommandCatalog.Row, _ b: CommandCatalog.Row) -> ComparisonResult {
            switch key {
            case .name: a.displayName.localizedStandardCompare(b.displayName)
            case .project: a.project.localizedStandardCompare(b.project)
            case .lastSeen: a.entry.lastSeenAt == b.entry.lastSeenAt ? .orderedSame
                : (a.entry.lastSeenAt < b.entry.lastSeenAt ? .orderedAscending : .orderedDescending)
            case .runs: a.entry.runCount == b.entry.runCount ? .orderedSame
                : (a.entry.runCount < b.entry.runCount ? .orderedAscending : .orderedDescending)
            }
        }
        return indexed.sorted { x, y in
            let order = compare(x.element, y.element)
            if order == .orderedSame { return x.offset < y.offset }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }.map(\.element)
    }

    private static func visible(_ document: CommandBookDocument) -> [CommandEntry] {
        document.entries.filter { !document.isHidden($0.id) }
    }

    private static func recentFirst(_ a: CommandEntry, _ b: CommandEntry) -> Bool {
        (a.lastSeenAt, a.id.uuidString) > (b.lastSeenAt, b.id.uuidString)
    }
}

extension CommandCatalog.Row {
    public var isRunning: Bool {
        switch status {
        case .runningInTmux, .runningExternally: true
        case .idle, .needsCompletion: false
        }
    }
}
