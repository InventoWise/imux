import Foundation
import TmuxCore

/// A sidebar group: sessions with the same starting directory (`#{session_path}`).
///
/// **Not an iMux concept of its own, and stores no state**: the group key is tmux's `session_path`,
/// which is set by `new-session -c`, can be changed with `attach-session -t <s> -c <dir>`, and does not change with `cd` in a pane
/// (so groups do not jump around because the user changes directory in the terminal). Same as Claude Code's sidebar grouping by project directory.
///
/// Chosen over other native tmux structures (evaluated 2026-10-16, measured on the user's default server):
/// - window / pane: each of 10 sessions has only 1 window, nothing to nest; window sub-rows already exist;
/// - `session_group`: all empty, and the semantics are "several sessions sharing the same set of windows"; using it as folders would change behavior;
/// - server (`-L` socket): closest to an environment, but needs more control connections, exactly the layer spec 2026-10-15 removed.
/// Relationship between a session's "home" (starting directory, `#{session_path}`) and the pane's current directory.
///
/// The group answers "what does this session belong to" (low frequency, changed explicitly by the user), the path bar answers "where is it right now" (follows `cd`).
/// The two are not mixed into one dimension: regrouping along with `cd` would make the list jump back and forth (owner chose option A, 2026-10-16).
public enum SessionHome {
    /// `path` is inside `home` (including home itself). A same-name prefix does not count: `/a/api` is not in `/a/ap`.
    public static func contains(_ path: String, home: String) -> Bool {
        let p = normalized(path), h = normalized(home)
        guard !h.isEmpty else { return true }
        return p == h || h == "/" || p.hasPrefix(h + "/")
    }

    /// Target of "Move to Group of Current Directory": only meaningful when the current directory differs from the starting directory.
    public static func adoptTarget(currentPath: String?, home: String) -> String? {
        guard let currentPath, !currentPath.isEmpty else { return nil }
        return normalized(currentPath) == normalized(home) ? nil : currentPath
    }

    /// Resolve symlinks first, then strip the trailing slash: on macOS `/tmp` is a symlink to `/private/tmp`, the `session_path` of `new-session -c /tmp`
    /// is the literal `/tmp`, yet the pane's `pane_current_path` reports the resolved `/private/tmp`
    /// (measured 2026-10-19); without resolving, the same directory would be marked "outside the starting directory". When the directory does not exist `realpath` fails and falls back to the literal.
    /// Used only for comparison; the group key (`SessionSection.group`) is still the literal `session_path`.
    private static func normalized(_ path: String) -> String {
        let resolved = path.isEmpty ? path : (realpath(path, nil).map { p in
            defer { free(p) }
            return String(cString: p)
        } ?? path)
        return resolved.count > 1 && resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved
    }
}

public struct SessionSection: Equatable, Identifiable, Sendable {
    /// Group key: the literal `session_path` (the home directory and the empty string fall into the same group, with the home directory as key).
    public let path: String
    /// Display name: the directory name; the home directory uses `homeTitle` (`tester@mac ~` in the sidebar); same-named different directories include the parent directory.
    public let title: String
    public let sessions: [TmuxSessionInfo]
    public var id: String { path }

    /// Display name of the home directory group: written as `tester@mac ~` following zsh's default prompt (`%n@%m %~`), matching what is seen in the terminal
    /// (owner decision, 2026-10-28: a group header with just `~` is too thin). Only the first segment of the host name is used, same as `%m`; when unavailable only the user name is written.
    static func homeTitle(user: String, host: String) -> String {
        let short = host.split(separator: ".", maxSplits: 1).first.map(String.init) ?? ""
        return short.isEmpty ? "\(user) ~" : "\(user)@\(short) ~"
    }

    /// The home directory group name of this machine. The host name uses `gethostname` -- it is what zsh's `%m` reads (measured here: `mac.lan` -> `mac`);
    /// `scutil --get LocalHostName` (`Tester-Mac-mini`) is the Bonjour name and does not match the prompt. Computed once: a host name change needs a restart to take effect, which is fine.
    public static let localHomeTitle: String = {
        var buffer = [CChar](repeating: 0, count: 256)
        let host = gethostname(&buffer, buffer.count) == 0 ? String(cString: buffer) : ""
        return homeTitle(user: NSUserName(), host: host)
    }()

    /// Group and sort. The home directory group goes first (owner decision, 2026-10-28: the search bar's "+" creates in ~, so a new session appears in the topmost group,
    /// which is convenient; it used to go last, on the grounds that it mostly held sessions opened ad hoc), the rest sort by display name (case-insensitive);
    /// within a group sort by session name (consistent with the old global sort). The group order returned is the sidebar order,
    /// `AppModel.sessions` flattens along it, so ⌘1–9 / ⌃Tab agree with the on-screen order.
    public static func group(_ sessions: [TmuxSessionInfo], home: String,
                             homeTitle: String = "~") -> [SessionSection] {
        func key(_ s: TmuxSessionInfo) -> String { s.path.isEmpty ? home : s.path }
        let buckets = Dictionary(grouping: sessions, by: key)
        let names = Dictionary(grouping: buckets.keys.filter { $0 != home },
                               by: { ($0 as NSString).lastPathComponent })
        let sections = buckets.map { path, members in
            let base = (path as NSString).lastPathComponent
            let title: String
            if path == home {
                title = homeTitle
            } else if (names[base]?.count ?? 0) > 1 {
                let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
                title = "\(parent)/\(base)"
            } else {
                title = base
            }
            return SessionSection(path: path, title: title,
                                  sessions: members.sorted { $0.name < $1.name })
        }
        return sections.sorted { a, b in
            if (a.path == home) != (b.path == home) { return a.path == home }
            let order = a.title.localizedCaseInsensitiveCompare(b.title)
            return order == .orderedSame ? a.path < b.path : order == .orderedAscending
        }
    }
}
