import Foundation
import TmuxCore

/// A destination in the sidebar: a session row or a window sub-row. The search field's ↑↓ moves the highlight among them, ↩ opens.
public enum SearchHit: Equatable, Hashable, Identifiable, Sendable {
    case session(String)   // sessionID
    case window(String)    // windowID

    public var id: String {
        switch self {
        case .session(let id): "s:\(id)"
        case .window(let id): "w:\(id)"
        }
    }
}

/// Session search of the sidebar (design doc §32). Originally the matching rules of the ⌘K jump panel; since 2026-10-28 the panel is gone,
/// and the search field sits permanently on the first row of the left column, filtering the session list below in place (modeled on the filter box atop Warp's vertical tabs).
///
/// **Substring matching, no fuzzy / edit distance.** §32 explicitly says "do not build a complex command palette",
/// and measured: the target user has only 7 sessions -- at this scale fuzzy matching only introduces
/// unexplainable behavior of the "why is this ranked first" kind.
///
/// It matches three things: session name, window name, **path** (starting directory and current directory). The path is not optional:
/// measured: the first four of the user's 7 sessions are all named `ccp...`, so searching by name alone barely discriminates, whereas the path
/// (`.../app-api` vs `.../app-web`) tells them apart at a glance.
///
/// **No reordering.** After filtering the original group order stays: the sidebar order is the ⌘1–9 order, and rows jumping around while typing
/// would make people lose track. The panel's old "session name > window name > path" ranking was retired with the panel.
public enum SessionSearch {
    /// One filtered group.
    struct Section: Equatable {
        let section: SessionSection
        /// Empty = nothing is drawn under the group header (collapsed).
        let rows: [Row]
    }

    /// One filtered session row, and the window sub-rows to draw under it.
    struct Row: Equatable {
        let session: TmuxSessionInfo
        let windows: [TmuxWindowInfo]
    }

    /// What the sidebar draws.
    ///
    /// - Empty query: all groups appear; a collapsed group shows only its header.
    /// - With a query: a group with no hit is omitted entirely; a collapsed group is temporarily expanded (a hit hidden inside a collapse is as good as not found).
    ///   A session name or path hit -> that session together with all its sub-rows; only a window hit -> keep only the hit sub-rows.
    ///
    /// `windowsOf` is the sidebar's sub-row rule (`AppModel.sidebarWindows`: listed only with >= 2 windows);
    /// matching window names looks at all windows in the snapshot -- a session with a single window can still be found by that window's name.
    static func visible(_ query: String,
                        sections: [SessionSection],
                        snapshot: TmuxSnapshot?,
                        collapsed: Set<String>,
                        windowsOf: (String) -> [TmuxWindowInfo]) -> [Section] {
        let needle = normalized(query)
        guard !needle.isEmpty else {
            return sections.map { section in
                Section(section: section,
                        rows: collapsed.contains(section.path) ? []
                            : section.sessions.map { Row(session: $0, windows: windowsOf($0.sessionID)) })
            }
        }
        func hit(_ text: String?) -> Bool { text?.lowercased().contains(needle) == true }
        return sections.compactMap { section in
            let rows: [Row] = section.sessions.compactMap { session in
                let shown = windowsOf(session.sessionID)
                if hit(session.name) || hit(session.path)
                    || hit(snapshot.flatMap { path(ofSession: session.sessionID, in: $0) }) {
                    return Row(session: session, windows: shown)
                }
                let all = snapshot?.windows(inSession: session.sessionID) ?? shown
                let matched = all.filter { window in
                    hit(window.name) || hit(snapshot.flatMap { path(ofWindow: window.windowID, in: $0) })
                }
                guard !matched.isEmpty else { return nil }
                let ids = Set(matched.map(\.windowID))
                return Row(session: session, windows: shown.filter { ids.contains($0.windowID) })
            }
            return rows.isEmpty ? nil : Section(section: section, rows: rows)
        }
    }

    /// Destinations from top to bottom on screen: the search field's ↑↓ moves the highlight along it.
    static func targets(_ sections: [Section]) -> [SearchHit] {
        sections.flatMap { section in
            section.rows.flatMap { row in
                [SearchHit.session(row.session.sessionID)] + row.windows.map { .window($0.windowID) }
            }
        }
    }

    /// Trim leading / trailing whitespace and lowercase. Whitespace only = not searching.
    static func normalized(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The path shown for a window = the current directory of its active pane.
    /// The same basis as what the sidebar / tab shows -- what search can hit must match what can be seen,
    /// otherwise "I clearly see this path, yet searching for it finds nothing" would happen.
    static func path(ofWindow windowID: String, in snapshot: TmuxSnapshot) -> String? {
        let panes = snapshot.panes(inWindow: windowID)
        return (panes.first(where: \.isActive) ?? panes.first)?.currentPath
    }

    static func path(ofSession sessionID: String, in snapshot: TmuxSnapshot) -> String? {
        let windows = snapshot.windows(inSession: sessionID)
        guard let window = windows.first(where: \.isActive) ?? windows.first else { return nil }
        return path(ofWindow: window.windowID, in: snapshot)
    }
}
