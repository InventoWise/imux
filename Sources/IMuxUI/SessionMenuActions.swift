import Foundation

/// Sidebar actions: the actions of the session right-click menu ("Copy" writes the pasteboard directly inside the view, not through here),
/// `open` on row click, and "+" new in the header.
///
/// A separate type rather than a list of closure parameters: `SessionSidebar` already has the model and activity as two
/// dependencies, and spreading out a string of closures would make the call site a wall, and adding a sixth action would require changing every call site.
public struct SessionMenuActions {
    public let open: (String) -> Void
    /// Click on a sidebar window sub-row: look at that window.
    public let openWindow: (String) -> Void
    public let rename: (String) -> Void
    /// Commit of an in-row rename: (sessionID, new name). Ends up in the same `IMuxSession.renameSession`
    /// as `rename` (which pops an alert), only the input box is in a different place.
    public let renameTo: (String, String) -> Void
    public let detachOthers: (String) -> Void
    /// **Only puts the confirmation up**, does not actually kill. The criteria and copy are in `SessionKillPlan` and
    /// `KillSessionSheet` -- "whether to ask" is the view's business, the command layer does not interfere.
    public let kill: (String) -> Void
    /// Create a session and switch to it: ⌘T, sidebar "New Session", and the group header "+" share this one entry, to avoid writing one each.
    /// The parameter is the starting directory: nil = tmux default (the starting directory of the attached session, see `IMuxSession.newSession`);
    /// the group header passes the group's `session_path`; "New Session in Folder…" passes the chosen directory.
    public let newSession: (String?) -> Void
    /// "New Session in Folder…": the folder button on the sidebar's "New Session" row, row right-click, ⌘O. Pops the system folder-chooser panel,
    /// and after choosing goes through `newSession(path)`; cancel does nothing.
    public let newSessionInFolder: () -> Void
    /// "Move to Group of Current Directory": (sessionID, directory) -> `IMuxSession.adoptDirectory`.
    public let adoptDirectory: (String, String) -> Void
    /// Sidebar "Ports" row: when open return to the terminal, when closed open the ports view (spec 2026-10-16-imux-port-view-design §3.1).
    public let togglePorts: () -> Void
    /// Sidebar "Runbook" row: same as above, opens the Runbook view (spec 2026-10-22-imux-runbook-main-view-design).
    public let toggleRunbook: () -> Void
    /// Right-click on a window sub-row (spec 2026-10-24-imux-one-command-one-session-design §3), all parameters are window IDs:
    /// rename (dialog), move to its own session, close (confirm first if programs are running inside).
    public let renameWindow: (String) -> Void
    public let moveWindowToNewSession: (String) -> Void
    public let closeWindow: (String) -> Void
    /// The "package.json" submenu of the group header / session row right-click: (directory containing package.json, session ID) -> menu items, nil = none.
    /// Runs in the current pane (owner decision, 2026-11-01): a session row means that session's active pane (switch to it first), a group header (session ID nil)
    /// means the focused pane on screen. Not in the public init: the menu item type is module-internal; set by `OverlayCoordinator.sessionMenuActions`.
    var packageScripts: (String, String?) -> BlockMenuItem? = { _, _ in nil }
    /// The "Stop X (Ctrl-C)" of the session row right-click: offered when that session's active pane is running a stoppable program (`OverlayCoordinator.stopItem`).
    var stopForeground: (String) -> BlockMenuItem? = { _ in nil }
    public init(open: @escaping (String) -> Void,
                openWindow: @escaping (String) -> Void,
                rename: @escaping (String) -> Void,
                renameTo: @escaping (String, String) -> Void,
                detachOthers: @escaping (String) -> Void,
                kill: @escaping (String) -> Void,
                newSession: @escaping (String?) -> Void,
                newSessionInFolder: @escaping () -> Void = {},
                adoptDirectory: @escaping (String, String) -> Void = { _, _ in },
                togglePorts: @escaping () -> Void = {},
                toggleRunbook: @escaping () -> Void = {},
                renameWindow: @escaping (String) -> Void = { _ in },
                moveWindowToNewSession: @escaping (String) -> Void = { _ in },
                closeWindow: @escaping (String) -> Void = { _ in }) {
        self.open = open
        self.openWindow = openWindow
        self.rename = rename
        self.renameTo = renameTo
        self.detachOthers = detachOthers
        self.kill = kill
        self.newSession = newSession
        self.newSessionInFolder = newSessionInFolder
        self.adoptDirectory = adoptDirectory
        self.togglePorts = togglePorts
        self.toggleRunbook = toggleRunbook
        self.renameWindow = renameWindow
        self.moveWindowToNewSession = moveWindowToNewSession
        self.closeWindow = closeWindow
    }
}
