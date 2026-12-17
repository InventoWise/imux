import TmuxCore

/// Pure queries used by keyboard navigation (spec 2026-10-15 §4). The sidebar order is the order of `sessions`.
extension AppModel {
    /// The `position`-th session in the sidebar (counting from 1, matching ⌘1–9). nil when out of range.
    public func sessionID(atSidebarPosition position: Int) -> String? {
        guard position >= 1, position <= sessions.count else { return nil }
        return sessions[position - 1].sessionID
    }

    /// The next / previous session in sidebar order (⌃Tab / ⌃⇧Tab), wrapping around. nil when there are fewer than 2.
    public func adjacentSessionID(_ delta: Int) -> String? {
        let count = sessions.count
        guard count > 1 else { return nil }
        let current = sessions.firstIndex { $0.sessionID == selectedSessionID } ?? 0
        return sessions[((current + delta) % count + count) % count].sessionID
    }

    /// The next / previous window of the current session ordered by index (⇧⌘] / ⇧⌘[), wrapping around.
    /// nil when there are fewer than 2 windows.
    public func adjacentWindowID(_ delta: Int) -> String? {
        guard let sessionID = selectedSessionID else { return nil }
        let windows = tabs(in: sessionID).sorted { $0.index < $1.index }
        let count = windows.count
        guard count > 1 else { return nil }
        let current = windows.firstIndex { $0.windowID == selectedWindowID } ?? 0
        return windows[((current + delta) % count + count) % count].windowID
    }

    /// The windows to list under a sidebar session row (spec 2026-10-15 §1 rule 3).
    /// Listed only when there are 2 or more: clicking the row of a 1-window session already gets there, so another row would be redundant
    /// (the owner's 10 sessions on 2026-10-15 all had 1 window).
    public func sidebarWindows(of sessionID: String) -> [TmuxWindowInfo] {
        let windows = tabs(in: sessionID).sorted { $0.index < $1.index }
        return windows.count >= 2 ? windows : []
    }
}
