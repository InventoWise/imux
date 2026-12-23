import Foundation

/// Icon category of a sidebar session row: classified by foreground process name (spec 2026-10-16 §3).
///
/// The input is the active pane's `pane_current_command`. **The table is pure data** (`processNames`):
/// adding a program means adding just one name; meaning is carried by the symbol; the tint (`tint`, in the view layer) is only an auxiliary cue.
enum ProcessCategory: Equatable, CaseIterable {
    case idleShell, remote, tunnel, aiAssistant, devServer
    case editor, monitor, container, database, other

    var symbol: String {
        switch self {
        case .idleShell: "terminal"
        case .remote: "server.rack"
        case .tunnel: "arrow.left.arrow.right"
        case .aiAssistant: "sparkles"
        case .devServer: "play"
        case .editor: "pencil"
        case .monitor: "waveform.path.ecg"
        case .container: "shippingbox"
        case .database: "cylinder"
        case .other: "ellipsis.circle"
        }
    }

    /// Category name, doubling as the accessibility label.
    var label: String {
        switch self {
        case .idleShell: L10n.tr("Idle shell", comment: "Process category")
        case .remote: L10n.tr("Remote", comment: "Process category")
        case .tunnel: L10n.tr("Tunnel", comment: "Process category")
        case .aiAssistant: L10n.tr("AI assistant", comment: "Process category")
        case .devServer: L10n.tr("Dev server", comment: "Process category")
        case .editor: L10n.tr("Editor", comment: "Process category")
        case .monitor: L10n.tr("Monitoring and logs", comment: "Process category")
        case .container: L10n.tr("Container", comment: "Process category")
        case .database: L10n.tr("Database", comment: "Process category")
        case .other: L10n.tr("Other program", comment: "Process category")
        }
    }

    /// Process names (lowercase). `other` is the fallback and is not in the table.
    private var processNames: [String] {
        switch self {
        case .idleShell: ["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "nu"]
        case .remote: ["ssh", "mosh", "mosh-client", "et", "autossh"]
        case .tunnel: ["ngrok", "cloudflared", "frpc", "bore", "tailscale"]
        case .aiAssistant: ["claude", "codex", "aider", "gemini", "opencode"]
        case .devServer: ["node", "bun", "deno", "python", "python3", "ruby", "go",
                          "java", "php", "cargo"]
        case .editor: ["vim", "nvim", "vi", "hx", "nano", "emacs", "micro"]
        case .monitor: ["htop", "btop", "top", "tail", "less", "watch", "glances"]
        case .container: ["docker", "docker-compose", "kubectl", "k9s", "lazydocker", "podman"]
        case .database: ["psql", "mysql", "redis-cli", "sqlite3", "mongosh"]
        case .other: []
        }
    }

    /// When tmux's foreground process name is not enough (a shell or something unrecognized), look at the pane's process tree: the first process in level order
    /// that is recognized and is not a shell decides the category. A foreground script (`bash run-all.sh` -> `cloudflared`),
    /// a `node` started by `make`, background jobs hanging off the shell are all classified correctly by this step.
    /// `descendants` comes from `PaneProcesses` (updated every 10 seconds); when empty it is the same as looking at `command` only.
    static func classify(command: String?, descendants: [String]) -> ProcessCategory {
        let direct = classify(command: command)
        guard direct == .idleShell || direct == .other else { return direct }
        for name in descendants {
            let category = classify(command: name)
            if category != .idleShell && category != .other { return category }
        }
        return direct
    }

    /// Lowercase and strip a leading `-` (a login shell shows as `-zsh`), then match exactly.
    /// An empty command (nil or empty string) counts as an idle shell.
    static func classify(command: String?) -> ProcessCategory {
        guard var name = command?.lowercased(), !name.isEmpty else { return .idleShell }
        if name.hasPrefix("-") { name.removeFirst() }
        return allCases.first { $0.processNames.contains(name) } ?? .other
    }
}

/// Row subtitle text (spec §4).
enum SessionRowText {
    /// Hover tooltip of a session row: "what is running · where relative to the group directory". It used to be an always-visible second line;
    /// once the group header shows the directory and the icon expresses the category, always showing it is redundant (user feedback), so it moved into the tooltip.
    /// The location is written only when it has **left the group directory**:
    /// - current directory = group directory: only the command; an idle shell shows the shell name (`-zsh` with the login prefix removed is written `zsh`);
    /// - under the group directory: `./src/api` -- developers think of location as a repo-relative path;
    /// - outside the group directory: the full path with the home directory abbreviated to `~`. This is the case most worth seeing at a glance (it has strayed).
    ///
    /// `base` is the session's `#{session_path}`; an empty string counts as the home directory (consistent with the grouping rule). A trailing slash is ignored.
    static func subtitle(command: String?, path: String, base: String, home: String) -> String {
        let shown = displayCommand(command)
        guard let location = location(path: path, base: base.isEmpty ? home : base, home: home) else {
            return shown
        }
        return shown.isEmpty ? location : "\(shown) · \(location)"
    }

    private static func displayCommand(_ command: String?) -> String {
        guard let command, !command.isEmpty else { return "" }
        // A login shell's argv[0] carries a `-` prefix (`-zsh`), a marker meant for the shell itself.
        return command.hasPrefix("-") ? String(command.dropFirst()) : command
    }

    /// nil = right in the group directory, nothing to write.
    private static func location(path: String, base: String, home: String) -> String? {
        if path.isEmpty { return nil }
        let raw = path
        let path = trimTrailingSlashes(path), base = trimTrailingSlashes(base)
        let home = trimTrailingSlashes(home)
        if path.isEmpty { return raw.isEmpty ? nil : "/" }   // root directory: the trailing slash was stripped away
        if path == base { return nil }
        if path.hasPrefix(base + "/") { return "./" + path.dropFirst(base.count + 1) }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~/" + path.dropFirst(home.count + 1) }
        return path
    }

    private static func trimTrailingSlashes(_ s: String) -> String {
        var s = Substring(s)
        while s.hasSuffix("/") { s = s.dropLast() }
        return String(s)
    }
}

extension SessionRowText {
    /// Not renamed: empty or all ASCII digits (tmux's default naming). Shared by "Copy" and the in-row ID display.
    static func isDefaultName(_ name: String) -> Bool {
        name.isEmpty || name.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    /// The session target: title of the right-click "Copy" and the start of what it copies (`agentHandoff`).
    /// The `$` prefix already means session in tmux, so "session" is not written again.
    /// The name is for humans, while the ID does not change after a rename and pins down the target precisely for the AI; when not renamed, the name and ID side by side would only be confusing, so only the ID is written.
    static func copyTarget(name: String, sessionID: String) -> String {
        isDefaultName(name) ? "tmux \(sessionID)" : "tmux \(name) (\(sessionID))"
    }

    /// What "Copy" puts on the pasteboard: the target plus one rule for the agent that receives it.
    ///
    /// The user and the agent type into the same prompt, and the agent's `send-keys` goes straight to the tmux server, so iMux cannot
    /// hold it back. Without the rule, Codex appended its command to a half-typed one and ran both (3 of 3 runs, codex-cli 0.180,
    /// tmux 3.8, 2026-12-22); with it, it left the input alone and reported back (6 of 6, English and Chinese), and still ran
    /// commands at an empty prompt and restarted a running service (4 of 4). The agent may ignore it: this is a request, not a lock.
    static func agentHandoff(name: String, sessionID: String) -> String {
        let target = copyTarget(name: name, sessionID: sessionID)
        return L10n.tr("\(target) — a terminal I also type in. Before sending keys, look at its last line with capture-pane: if the prompt already has text I haven't run, don't press Enter or clear it; tell me instead.", comment: "Copied for a coding agent; argument is the session target. Keep it on one line")
    }

    /// Catalog key of `agentHandoff`, for checking its translation.
    static let agentHandoffKey = "%@ — a terminal I also type in. Before sending keys, look at its last line with capture-pane: if the prompt already has text I haven't run, don't press Enter or clear it; tell me instead."
}

/// Display rules of the right-click menu (pure functions, easy to unit test).
enum SessionMenuRule {
    /// Number of terminals attached to that session other than iMux itself.
    /// iMux's control connection hangs only on the currently selected session (consistent with how `isSharedWithOthers(includingSelf:)`
    /// is used), so only the selected row subtracts itself.
    ///
    /// **This is an approximation.** The real attach location is `IMuxSession.attachedSessionID`, but it is
    /// `@ObservationIgnored` and the view cannot see changes; making it observable is beyond this task. During the
    /// round trip of switching sessions (`selectedSessionID` changes first, the `switch-client` reply and snapshot arrive later) the count is
    /// off by one. Harmless: when wrongly shown, `detachOtherClients` excludes itself by client name, so a click is a no-op;
    /// when wrongly hidden it lasts only until the snapshot lands. When `switch-client` fails or no session is selected, the deviation lasts
    /// until the next snapshot or switch -- equally harmless.
    static func otherClients(attached: Int, isSelected: Bool) -> Int {
        max(0, attached - (isSelected ? 1 : 0))
    }
}

/// Commit rules of the in-row rename (pure functions, easy to unit test).
enum SessionRename {
    /// After trimming whitespace from the draft: empty or equal to the current name -> nil (no command sent); otherwise return the name to commit.
    /// An empty string cannot be committed: when the rename field is cleared the name must not be wiped (`renameSession` has the same gate,
    /// and blocking here avoids a wasted command and a wasted snapshot refresh).
    static func normalized(draft: String, current: String) -> String? {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == current ? nil : trimmed
    }
}

/// Bookkeeping of the in-row rename state (a pure value type, easy to unit test).
///
/// The invariant to guarantee: `TerminalFocus.beginRenaming` and `endRenaming` are **paired, once each** --
/// missing an end leaves the window permanently "renaming", the terminal cannot take focus back, and all pane shortcuts stop working.
/// So the three entry points (begin / end / row disappears) all return "whether the caller should touch the guard now", rather than letting the caller guess.
struct InlineRename: Equatable {
    private(set) var editingID: String?

    /// Begin editing `id`. Returns true = the guard is not yet held, the caller must `beginRenaming`;
    /// when another row is being edited the target just switches, the guard carries over (returns false), and it is not counted twice.
    mutating func begin(_ id: String) -> Bool {
        let acquire = editingID == nil
        editingID = id
        return acquire
    }

    /// End editing. Returns true = it was indeed editing before, the caller must `endRenaming`;
    /// idempotent: after a commit the TextField disappears and still fires `onDisappear`, and that one must be a no-op.
    mutating func end() -> Bool {
        defer { editingID = nil }
        return editingID != nil
    }

    /// Ends only when `id` is still the row being edited; otherwise a no-op.
    /// Scenario: while A is being renamed, double-click B, the target switches to B, and A's input then disappears and fires its
    /// `onDisappear` -- that one must not end B's editing and the guard together. Return value same as `end()`.
    mutating func end(for id: String) -> Bool {
        editingID == id ? end() : false
    }

    /// If the session being edited is no longer in the current list (terminated / removed), end editing. Return value same as `end()`.
    mutating func sessionsChanged(existing: [String]) -> Bool {
        guard let id = editingID, !existing.contains(id) else { return false }
        return end()
    }
}
