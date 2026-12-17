import Foundation
import TmuxCore

/// Returning windows that old versions pinned.
///
/// Before spec 2026-10-15, every window in the block grid was pinned to the block's size with `resize-window`,
/// and tagged with `@imux_pinned` (tmux cannot tell "was pinned": measured on 3.6a, `#{window_manual}`
/// is always empty). After the grid was removed nothing is pinned any more, but the user's server may still hold pins the previous version did not get to return,
/// so on connect (`IMuxSession.connect` -> `healStalePins`) only the tagged ones are returned,
/// and sizes the user produced with their own `resize-window` are left alone.
///
/// **When to delete all of this:** once `tmux list-windows -a -F '#{@imux_pinned}'` on the user's server
/// is all empty.
public enum WindowPinning {
    /// The tmux user option used as the tag. tmux accepts only custom option names starting with `@`.
    public static let marker = "@imux_pinned"

    /// Tagged windows emit the window id, untagged ones emit an empty string (the else branch of `#{?…,…,}`),
    /// so the output contains blank lines that must be filtered when parsing.
    public static let markedFormat = "#{?\(marker),#{window_id},}"

    /// The command string used on the control protocol path.
    public static let listMarkedCommand = "list-windows -a -F '\(markedFormat)'"

    public static func markedWindowIDs(from output: String) -> [String] {
        output.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("@") }
    }

    /// Startup self-heal: release all the pins left by old versions.
    public static func healCommands(for windowIDs: [String]) -> [String] {
        windowIDs.flatMap(unpinCommands(window:))
    }

    /// Unpin = unset the window-level `window-size`, so it returns to the global value (default `latest`).
    ///
    /// **`resize-window -A` must not be used** (that is how it was originally written): `resize-window` with any argument sets this window's
    /// `window-size` to `manual` (measured on 3.6a, `show -w` reads back `window-size manual`).
    /// That leaves the window permanently pinned after unpinning, and `refresh-client -C` can never change it afterward -- on 2026-10-16
    /// all 10 windows on the user's server sat at 80x24 with only a small black box left in iMux's main area, and this was what left it.
    /// After unsetting the option tmux recomputes the size by the client on the spot (measured: reporting 150x40, it sat at 80x24 before unsetting and 150x40 after).
    static func unpinCommands(window: String) -> [String] {
        ["set -uw -t \(window) window-size", "set -uw -t \(window) \(marker)"]
    }

    /// The marker for the one-time migration (a server-global user option). Once set, it is not migrated again.
    static let sizeMigrationMarker = "@imux_window_size_migrated"

    /// List the ids of all windows (used by the migration).
    static let listAllWindowsCommand = "list-windows -a -F '#{window_id}'"
}

// MARK: - Startup self-heal

extension WindowPinning {
    /// Return the pins left on the server by **old versions** (before spec 2026-10-15).
    ///
    /// Run once after connecting. It lives in `WindowPinning` rather than
    /// `IMuxSession`: the three things this round trip needs to know (the command listed, how the output is parsed,
    /// what unpinning sends) are all in this file, and spreading it to the connection side would split the same knowledge across two places.
    ///
    /// If it fails, so be it: self-heal is best effort, and failing to get the list must not drag the connection down -- the tags stay on the server,
    /// and the next launch has another chance.
    @MainActor
    public static func healStalePins(using client: TmuxControlClient) async {
        guard let response = try? await client.run(listMarkedCommand),
              !response.isError else { return }
        for command in healCommands(for: markedWindowIDs(from: response.text)) {
            _ = try? await client.run(command)
        }
        await migrateManualSizes(using: client)
    }

    /// One-time migration: unset the window-level `window-size` of all windows.
    ///
    /// Old versions' pins and old versions' returns (`resize-window -A`) both leave a window-level `manual`, while the tags were cleared long ago,
    /// so returning by tag cannot find them. tmux cannot tell who set `manual`, so this step **also** restores windows the user
    /// `resize-window`ed themselves -- the owner chose this approach on 2026-10-16 (all windows on that server were
    /// `manual` left by the old version). Done only once: after finishing, record `sizeMigrationMarker` on the server;
    /// if the marker was lost midway it was not written, the next connection redoes it, and `set -u` is idempotent by itself.
    @MainActor
    static func migrateManualSizes(using client: TmuxControlClient) async {
        guard let marked = try? await client.run("show-options -gqv \(sizeMigrationMarker)"),
              !marked.isError, marked.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let windows = try? await client.run(listAllWindowsCommand), !windows.isError else { return }
        for window in markedWindowIDs(from: windows.text) {
            _ = try? await client.run("set -uw -t \(window) window-size")
        }
        _ = try? await client.run("set -g \(sizeMigrationMarker) 1")
    }
}
