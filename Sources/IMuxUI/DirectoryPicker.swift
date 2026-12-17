import AppKit
import TmuxCore

/// The system folder-chooser panel (`NSOpenPanel`). Shared by the command edit box's "Choose…" and "New Session in Folder…".
@MainActor
enum DirectoryPicker {
    /// A panel is already open. The shortcut monitor does not look at which window the key lands in (with the panel as key window ⌘O still reaches
    /// `PaneShortcut`), and without blocking, pressing ⌘O twice would stack a second panel.
    private static var isPresenting = false

    /// - Parameters:
    ///   - start: the directory the panel rests on when it opens.
    ///   - prompt: the confirm button's text; nil uses the system default ("Open").
    ///   - window: when given, attached as a sheet to this window — with multiple displays a standalone panel may appear on another screen and look unresponsive
    ///     (the standard Sparkle window got burned by this); nil is a standalone modal panel. The command edit box is itself a SwiftUI sheet,
    ///     and attaching a sheet on top of it is unverified, so there the standalone panel is kept.
    /// - Returns: the path of the chosen directory; nil on cancel, or when a panel is already open.
    static func choose(startingAt start: String?, prompt: String? = nil,
                       in window: NSWindow? = nil) async -> String? {
        guard !isPresenting else { return nil }
        isPresenting = true
        defer { isPresenting = false }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if let start { panel.directoryURL = URL(fileURLWithPath: start, isDirectory: true) }
        if let prompt { panel.prompt = prompt }
        let response = if let window { await panel.beginSheetModal(for: window) } else { panel.runModal() }
        guard response == .OK else { return nil }
        return panel.url?.path
    }

    /// The starting point of the "New Session in Folder…" panel: the start directory of the session the control connection is attached to.
    /// It is exactly what tmux uses when ⌘T carries no `-c` (`server_client_get_cwd` falls back to the attached session,
    /// measured on tmux 3.8), so confirming directly = ⌘T. With no session, or an empty start directory, use the home directory
    /// (consistent with the sidebar grouping putting an empty path into the home directory).
    nonisolated static func startDirectory(sessions: [TmuxSessionInfo], attachedSessionID: String?,
                                           home: String) -> String {
        let path = sessions.first { $0.sessionID == attachedSessionID }?.path ?? ""
        return path.isEmpty ? home : path
    }
}
