import Foundation

/// One item to launch (spec §7.1, §7.2).
public struct LaunchItem: Equatable, Sendable, Identifiable {
    public let entryID: UUID
    public let command: String
    public let cwd: String
    public let windowName: String
    /// Target session (the command's source session); nil = no source (added manually, external terminal), open a new session named after the command
    /// (spec 2026-10-24-imux-one-command-one-session-design §2).
    public let session: String?
    /// Starting directory when creating a session; nil = use `cwd` (see `RestartOffer.Item.sessionPath`).
    public let sessionPath: String?
    /// Window name still reusable in the target session: the source window recorded in the notebook (names from automatic-rename such as `node`, `zsh`).
    public let reuseWindowName: String?
    /// Restoring from the auto backup: when the target session exists and has no reusable window, add a window to it, rebuilding a multi-window session as it was.
    /// All other entry points always open a new session and don't add windows to an existing one.
    public let restoresLayout: Bool
    public var id: UUID { entryID }

    public init(entryID: UUID, command: String, cwd: String, windowName: String, session: String?,
                sessionPath: String? = nil, reuseWindowName: String? = nil, restoresLayout: Bool = false) {
        self.entryID = entryID; self.command = command; self.cwd = cwd
        self.windowName = windowName; self.session = session; self.sessionPath = sessionPath
        self.reuseWindowName = reuseWindowName; self.restoresLayout = restoresLayout
    }
}

public enum LaunchPlanner {
    public static let maxWindowNameLength = 24

    /// Program name plus the first non-option argument: `pnpm dev`, `ngrok http`, `bash run-all.sh`.
    /// Measured: after naming with `new-window -n`, `automatic-rename` is off, so the name won't be changed to `node`.
    public static func windowName(for command: String) -> String {
        let words = command.split(separator: " ").map(String.init)
        guard let first = words.first else { return command }
        let program = (first as NSString).lastPathComponent
        let argument = words.dropFirst().first { !$0.hasPrefix("-") && $0 != "|" }
        var name = argument.map { "\(program) \(($0 as NSString).lastPathComponent)" } ?? program
        if name.count > maxWindowNameLength {
            name = String(name.prefix(maxWindowNameLength - 1)) + "…"
        }
        return name
    }

    /// Session name: tmux replaces `.` and `:` with `_`; replace them here first, so the sidebar and the per-session history file show the same name.
    public static func sessionName(for name: String) -> String {
        name.replacingOccurrences(of: ".", with: "_").replacingOccurrences(of: ":", with: "_")
    }

    /// On a duplicate name add `-2`, `-3`…
    public static func uniqueSessionName(_ base: String, existing: Set<String>) -> String {
        guard existing.contains(base) else { return base }
        var n = 2
        while existing.contains("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }

    /// Only ticked ones that need no completion; those with a target session come first, keeping the proposal order within a group.
    /// Those restored from a backup keep the original window name and are rebuilt as they were; other window names follow the command (the user-given name if there is one),
    /// and the original window name is only used to recognize a reusable window.
    public static func items(from offer: RestartOffer, selected: Set<UUID>) -> [LaunchItem] {
        let chosen = offer.items.filter { selected.contains($0.entryID) && !$0.needsCompletion }
        func make(_ item: RestartOffer.Item) -> LaunchItem {
            if item.restoresLayout {
                return LaunchItem(entryID: item.entryID, command: item.command, cwd: item.cwd,
                                  windowName: item.window ?? windowName(for: item.command), session: item.session,
                                  sessionPath: item.sessionPath, restoresLayout: true)
            }
            return LaunchItem(entryID: item.entryID, command: item.command, cwd: item.cwd,
                              windowName: item.title ?? windowName(for: item.command), session: item.session,
                              sessionPath: item.sessionPath, reuseWindowName: item.window)
        }
        return chosen.filter { $0.session != nil }.map(make) + chosen.filter { $0.session == nil }.map(make)
    }
}
