import Foundation

/// Field separation and sanitization for the snapshot format.
///
/// **What must be blocked**: `window_name`, `session_name`, `pane_title`,
/// `pane_current_path` and `pane_current_command` can all legitimately contain `|` — the window name
/// is typed by the user (wired to the rename box since T4), the pane title can be set freely by applications via OSC,
/// and one directory named `a|b` in a path is enough. Once it does, the fields after the separator point are **all shifted by one**,
/// while the two guards (`f.count >= N`, `f[2].hasPrefix("%")`) both sit before the shift point and still pass:
/// **no error, just wrong reads**. What gets misread is precisely `cursor_x/y`, `alternate_on`,
/// `keypad_cursor_flag`, `mouse_*` — `PaneStateRestorer` consumes them one by one to synthesize VT state,
/// and the symptom is "the terminal behaves strangely after switching back to this tab", the hardest class of bug to attribute.
///
/// **Why not switch to 0x1F** (ASCII Unit Separator, the textbook fix): measured, it does not
/// work with tmux — tmux replaces **any control byte** in format output with `_` (0x1F and TAB were
/// both tried: `#{session_id}<0x1F>#{session_name}` reads back as `$0_t`).
/// The separator must be a printable character.
///
/// **So it walks on two legs** (both finalized by measurement, tmux 3.6a):
/// 1. Fields the user types and that must round-trip verbatim (session/window names) are **placed in the last slot of the format**
///    and parsed with a bounded-count split — everything before is ID / number / flag / layout,
///    which cannot contain `|`, and a `|` in the name stays untouched in the last segment. Zero loss.
/// 2. Free text used only for display (pane path / command / title) is sanitized **server-side**:
///    `#{s/[|]/_/:var}` makes tmux replace `|` with `_` before sending it to us. The cost is that a
///    `|` in such values displays as `_` (rare and display-only), and in return these three fields can never shift
///    the 25 VT state bits behind them.
public enum TmuxFormat {
    public static let separator: Character = "|"
    public static var separatorString: String { String(separator) }

    /// Wrap a free-text field in server-side sanitization. Pass the variable name (without `#{}`).
    public static func sanitized(_ variable: String) -> String {
        "#{s/[\(separator)]/_/:\(variable)}"
    }
}

public struct TmuxSessionInfo: Sendable, Equatable, Identifiable {
    public let sessionID: String
    public let name: String
    /// `#{session_attached}` is a **client count**, not a boolean. The distinction is required:
    /// deciding "is this session still being watched by someone else" depends on it, and the window size is server-side
    /// shared state (design doc §58); grabbing the size would squeeze other people's terminals.
    // A new field must decide whether it goes into the projection of `TmuxSnapshot.equalsIgnoringVolatile` (default no = the periodic refresh cannot see it).
    public let attachedClients: Int
    public let activity: Int
    /// `#{session_path}`: the session's starting directory (the one set by `new-session -c` / `attach-session -c`),
    /// which does not change with `cd` in the pane. The sidebar groups by it (like Claude Code grouping by project directory). Sanitized server-side,
    /// so a `|` in the path displays as `_`. `var` + default value: can be omitted in the memberwise init (tests and old call sites).
    /// Goes into the `equalsIgnoringVolatile` projection: `attach-session -c` changes it without a structural event, so the periodic refresh must see it.
    public var path: String = ""
    public var id: String { sessionID }

    public var attached: Bool { attachedClients > 0 }

    /// Other clients besides us are connected — the window size must not be changed then.
    public func isSharedWithOthers(includingSelf: Bool) -> Bool {
        attachedClients > (includingSelf ? 1 : 0)
    }

    /// The name is in the **last slot** — a user can call a session `a|b`; before it come the ID, numbers and the sanitized path.
    public static let format = [
        "#{session_id}", "#{session_attached}", "#{session_activity}",
        TmuxFormat.sanitized("session_path"), "#{session_name}",
    ].joined(separator: TmuxFormat.separatorString)

    public static func parse(_ line: String) -> TmuxSessionInfo? {
        let f = line.split(separator: TmuxFormat.separator, maxSplits: 4,
                           omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 5, f[0].hasPrefix("$") else { return nil }
        return TmuxSessionInfo(sessionID: f[0], name: f[4],
                               attachedClients: Int(f[1]) ?? 0, activity: Int(f[2]) ?? 0, path: f[3])
    }
}

public struct TmuxWindowInfo: Sendable, Equatable, Identifiable {
    public let sessionID: String
    public let windowID: String
    public let index: Int
    public let name: String
    public let isActive: Bool
    public let layout: String
    /// A pane in this window is zoomed (`resize-pane -Z`).
    ///
    /// In the zoomed state `layout` (`window_layout`) is still the complete layout from before zooming, and the zoomed pane is always the
    /// active pane: tmux 3.3's `window_zoom` first makes the target active; measured on 3.6a,
    /// after `select-pane -Z` `active=%0 zoomed=1`. The default value lets the memberwise init omit it.
    public var isZoomed: Bool = false
    public var id: String { windowID }

    /// The name is in the **last slot** (the rename box feeds straight into it and it must round-trip verbatim).
    /// `window_layout` contains only hex digits, commas, `x` and brackets, and `window_zoomed_flag` is 0/1;
    /// neither can contain `|`, so placing them before the name is safe.
    public static let format = [
        "#{session_id}", "#{window_id}", "#{window_index}",
        "#{window_active}", "#{window_layout}", "#{window_zoomed_flag}", "#{window_name}",
    ].joined(separator: TmuxFormat.separatorString)

    public static func parse(_ line: String) -> TmuxWindowInfo? {
        // maxSplits stops at the last slot: a `|` in the name stays intact in f[6].
        let f = line.split(separator: TmuxFormat.separator, maxSplits: 6,
                           omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 7, f[1].hasPrefix("@") else { return nil }
        return TmuxWindowInfo(sessionID: f[0], windowID: f[1], index: Int(f[2]) ?? 0,
                              name: f[6], isActive: f[3] == "1", layout: f[4],
                              isZoomed: f[5] == "1")
    }
}

/// The parsed result of `@imux_exit`: the exit code and the time it was written (epoch seconds).
public struct PaneExit: Sendable, Equatable {
    public let code: Int
    public let epoch: Int

    public init(code: Int, epoch: Int) {
        self.code = code
        self.epoch = epoch
    }

    /// `code:epoch`; any parse failure (empty, garbage, half missing, negative epoch) gives nil.
    /// The option value may be arbitrary text the user `set -p` themselves, so this must be tolerant rather than crash.
    public static func parse(_ text: String) -> PaneExit? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let code = Int(parts[0]), let epoch = Int(parts[1]),
              code >= 0, epoch >= 0 else { return nil }
        return PaneExit(code: code, epoch: epoch)
    }
}

/// "There is an error line in the pane's visible area": tmux's `#{C/r:regex}` searches the screen content inside the server,
/// and the sidebar uses it to mark still-running programs as "error while running" (the `%output` of background sessions is not pushed to us, so we can only ask the server).
///
/// Measured (tmux 3.8): it searches only the visible area, not the scrollback — once the error scrolls off screen the value returns to 0; the value is the line number of the first match,
/// so it is wrapped in `#{?…,1,0}`, otherwise the line number changes as the output scrolls and the subscription and snapshot are judged "changed" every second.
public enum PaneErrorOutput {
    /// Only recognizes `ERROR` / `FATAL`, `Error:` / `TypeError:`, `panic:`, `Traceback` at the start of a line (may skip a bracketed prefix like `[timestamp]`);
    /// an `error` in the middle of a line (`0 errors`, `no ERROR here`) does not count, otherwise normal output would be falsely reported.
    /// Measured hits: `[ERROR] [Startup] …`, `[12:00:00.000] ERROR (api): …`, `FATAL x`, `TypeError: …`;
    /// misses: `[WARNING] …`, `[INFO] no ERROR here`, `0 errors`, `2026-11-02 ERRORS`.
    ///
    /// `\`, `$`, `,`, `}`, `#` must not appear: the format is sent wrapped in double quotes over the control connection (tmux expands `$` inside double quotes and
    /// eats `\`), `,` is the separator of `#{?…}`, `}` would end the format early, and `#` would be treated as a format and expanded again.
    /// So a literal bracket is written `[[]` / `[]]`, not escaped with a backslash.
    public static let pattern =
        "^ *([[][^]]*[]] *)*[[]?(ERROR|FATAL)[]]?[] :]|^([A-Z][A-Za-z]*)?Error: |^panic: |^Traceback "

    /// A match = `1`, otherwise `0`.
    public static let format = "#{?#{C/r:\(pattern)},1,0}"

    /// The ICU spelling equivalent to `pattern`: the screen fetched by `capture-pane` is matched line by line inside iMux.
    /// `#{C/r:}` returns only the line number of the topmost match (measured on 3.8); when an old error is still on screen it cannot tell apart
    /// the new errors below it, so counting line numbers requires matching ourselves. Whether the two sides agree is checked sample by sample by the end-to-end tests.
    /// The `NSRegularExpression` documentation states it is immutable and thread-safe.
    nonisolated(unsafe) static let lineRegex = try! NSRegularExpression(
        pattern: #"^ *(\[[^\]]*\] *)*\[?(ERROR|FATAL)\]?[\] :]|^([A-Z][A-Za-z]*)?Error: |^panic: |^Traceback "#)

    /// The line numbers of error lines in the output of `capture-pane -p` (one line = one visible line, 0-based).
    public static func errorRows(in lines: [String]) -> [Int] {
        lines.indices.filter { i in
            let line = lines[i]
            return lineRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        }
    }
}

public enum PaneMouseMode: Sendable, Equatable {
    case off, standard, button, all
}

public struct TmuxPaneInfo: Sendable, Equatable, Identifiable {
    public let sessionID: String
    public let windowID: String
    public let paneID: String
    public let index: Int
    public let isActive: Bool
    public let width: Int
    public let height: Int
    public let currentPath: String
    public let currentCommand: String
    public let title: String
    public let cursorX: Int
    public let cursorY: Int

    // VT mode bits — input for rebuilding state at attach (design doc §15.2).
    public let alternateOn: Bool
    public let wrap: Bool
    public let cursorVisible: Bool
    public let insertMode: Bool
    public let applicationCursorKeys: Bool
    public let applicationKeypad: Bool
    public let originMode: Bool
    public let scrollRegion: ClosedRange<Int>
    public let savedCursorX: Int?
    public let savedCursorY: Int?
    public let mouseMode: PaneMouseMode
    public let mouseSGR: Bool

    // The rectangle it occupies in the window grid, closed cell intervals (design doc §50).
    // Comes straight from tmux's accessors, not from parsing `#{window_layout}` — see `PaneRect` for why.
    public let left: Int
    public let top: Int
    public let right: Int
    public let bottom: Int

    /// The pid of the first process in the pane (usually the shell, but in a pane started directly with a program, e.g. `tmux new-window 'vim'`,
    /// it is that program itself). The ownership inference of port forensics
    /// relies on it: walking up via `ppid` from the listening process, the first ancestor that hits this is the
    /// pane that holds the port — the walk only requires "is an ancestor", not "is a shell", so the distinction does not
    /// affect the correctness of attribution.
    ///
    /// A purely numeric field, not subject to the `|` sanitization of `TmuxFormat`, so placing it at the end of the format is safe.
    public let panePID: Int32

    /// The "exit code of the previous command" that the shell hook writes into the pane user option `@imux_exit`
    /// (format `code:epoch`, see `docs/shell-integration.md`). Hook not installed / content invalid = nil.
    public let lastExit: PaneExit?

    /// Whether the visible area has an error line (`PaneErrorOutput`). A line in the old format (missing this slot) = false.
    public let errorVisible: Bool

    public var id: String { paneID }

    /// An explicit memberwise init. `panePID` has a default and is placed last so that existing construction sites
    /// (5 in tests) are unaffected; the production path `parse` passes it explicitly.
    public init(sessionID: String, windowID: String, paneID: String, index: Int,
                isActive: Bool, width: Int, height: Int, currentPath: String,
                currentCommand: String, title: String, cursorX: Int, cursorY: Int,
                alternateOn: Bool, wrap: Bool, cursorVisible: Bool, insertMode: Bool,
                applicationCursorKeys: Bool, applicationKeypad: Bool, originMode: Bool,
                scrollRegion: ClosedRange<Int>, savedCursorX: Int?, savedCursorY: Int?,
                mouseMode: PaneMouseMode, mouseSGR: Bool,
                left: Int, top: Int, right: Int, bottom: Int, panePID: Int32 = 0,
                lastExit: PaneExit? = nil, errorVisible: Bool = false) {
        self.sessionID = sessionID; self.windowID = windowID; self.paneID = paneID
        self.index = index; self.isActive = isActive; self.width = width; self.height = height
        self.currentPath = currentPath; self.currentCommand = currentCommand; self.title = title
        self.cursorX = cursorX; self.cursorY = cursorY
        self.alternateOn = alternateOn; self.wrap = wrap; self.cursorVisible = cursorVisible
        self.insertMode = insertMode; self.applicationCursorKeys = applicationCursorKeys
        self.applicationKeypad = applicationKeypad; self.originMode = originMode
        self.scrollRegion = scrollRegion
        self.savedCursorX = savedCursorX; self.savedCursorY = savedCursorY
        self.mouseMode = mouseMode; self.mouseSGR = mouseSGR
        self.left = left; self.top = top; self.right = right; self.bottom = bottom
        self.panePID = panePID
        self.lastExit = lastExit
        self.errorVisible = errorVisible
    }

    /// The shape the geometry module needs. `width`/`height` are two spellings of the same fact as it
    /// (tmux gives both `pane_width` and the two edges); no consistency check is done here:
    /// if they really disagree, the format is already shifted, and the guard in `parse` is where it should be caught.
    public var rect: PaneRect {
        PaneRect(paneID: paneID, left: left, top: top, right: right, bottom: bottom)
    }

    /// The three free-text fields (path / command / title) go through server-side sanitization rather than being moved to the end:
    /// there are three of them and moving to the end can save only the last one; and all of them are display-only
    /// (`pane_current_command` is additionally used for T5's "is the foreground a shell" check, and a shell name
    /// cannot contain `|`), so displaying `|` as `_` is an acceptable cost. In return the 18 VT state bits
    /// after them can never be shifted by any input.
    ///
    /// Split into an array instead of concatenating one string constant: the field-count guard of `parse` is anchored to
    /// `formatFields.count`, no longer a bare number to be kept in sync with the index table by hand. This anchoring is not
    /// decoration — review measured that with the guard written as a bare `33`, changing this array would silently
    /// desynchronize the guard from the index table, and such a regression is completely invisible to tests (after the wrong change 15 tests were
    /// still all green), while production would crash with `f[32]` out of range. See the guard in `parse` below
    /// and the test `formatFieldsCountMatchesGuard`.
    /// `internal`: only `format` (same file) and the guard of `parse` use it, and tests go through
    /// `@testable import`. There is no cross-module consumer, so it need not enter the public API surface.
    // A new slot must also decide whether it goes into the projection of `TmuxSnapshot.equalsIgnoringVolatile`
    // (the test `volatileProjectionCoversFields` reminds you when the field count changes).
    static let formatFields = [
        "#{session_id}", "#{window_id}", "#{pane_id}", "#{pane_index}", "#{pane_active}",
        "#{pane_width}", "#{pane_height}",
        TmuxFormat.sanitized("pane_current_path"), TmuxFormat.sanitized("pane_current_command"),
        TmuxFormat.sanitized("pane_title"), "#{cursor_x}", "#{cursor_y}",
        "#{alternate_on}", "#{wrap_flag}",
        "#{cursor_flag}", "#{insert_flag}", "#{keypad_cursor_flag}", "#{keypad_flag}",
        "#{origin_flag}", "#{scroll_region_upper}", "#{scroll_region_lower}",
        "#{saved_cursor_x}", "#{saved_cursor_y}", "#{mouse_any_flag}", "#{mouse_standard_flag}",
        "#{mouse_button_flag}", "#{mouse_all_flag}", "#{mouse_sgr_flag}",
        "#{pane_left}", "#{pane_top}", "#{pane_right}", "#{pane_bottom}", "#{pane_pid}",
        // Only ever 0 / 1. A slot added later, inserted before `@imux_exit` (user text must stay last).
        PaneErrorOutput.format,
        // Arbitrary text that the user (or the hook) can write, sanitized server-side; **placed last** and may be absent when parsing:
        // lines missing this slot (old fixtures, hand-built) parse as usual, with lastExit = nil.
        TmuxFormat.sanitized("@imux_exit"),
    ]

    /// Required slot count = total slot count - 2 (the trailing error flag and `@imux_exit` may be absent).
    /// The guard is anchored to `formatFields`, no bare number; the index table before the last two slots is unaffected.
    static var requiredFieldCount: Int { formatFields.count - 2 }
    public static let format = formatFields.joined(separator: TmuxFormat.separatorString)

    public static func parse(_ line: String) -> TmuxPaneInfo? {
        // Positional parsing is safe here: the three free-text fields were already sanitized server-side,
        // and the other 30 slots are IDs / numbers / flags, none of which can contain the separator.
        let f = line.components(separatedBy: TmuxFormat.separatorString)
        guard f.count >= Self.requiredFieldCount, f[2].hasPrefix("%") else { return nil }

        // Measured: saved_cursor_x/y is an empty string on a new pane and must not be treated as 0.
        func optionalInt(_ s: String) -> Int? { s.isEmpty ? nil : Int(s) }
        func int(_ s: String) -> Int { Int(s) ?? 0 }
        func flag(_ s: String) -> Bool { s == "1" }

        let upper = int(f[19])
        let lower = int(f[20])
        let mouse: PaneMouseMode = {
            if flag(f[26]) { return .all }
            if flag(f[25]) { return .button }
            if flag(f[24]) { return .standard }
            return .off
        }()

        return TmuxPaneInfo(
            sessionID: f[0], windowID: f[1], paneID: f[2], index: int(f[3]), isActive: flag(f[4]),
            width: int(f[5]), height: int(f[6]), currentPath: f[7], currentCommand: f[8],
            title: f[9], cursorX: int(f[10]), cursorY: int(f[11]),
            alternateOn: flag(f[12]), wrap: flag(f[13]), cursorVisible: flag(f[14]),
            insertMode: flag(f[15]), applicationCursorKeys: flag(f[16]),
            applicationKeypad: flag(f[17]), originMode: flag(f[18]),
            scrollRegion: upper...Swift.max(upper, lower),
            savedCursorX: optionalInt(f[21]), savedCursorY: optionalInt(f[22]),
            mouseMode: mouse, mouseSGR: flag(f[27]),
            left: int(f[28]), top: int(f[29]), right: int(f[30]), bottom: int(f[31]),
            panePID: Int32(f[32]) ?? 0,
            // 35 slots = the current format; 34 slots = a line from before the error flag was added (the last slot is `@imux_exit`).
            lastExit: f.count > 34 ? PaneExit.parse(f[34]) : f.count == 34 ? PaneExit.parse(f[33]) : nil,
            errorVisible: f.count > 34 && flag(f[33]))
    }
}

public struct TmuxSnapshot: Sendable, Equatable {
    public let sessions: [TmuxSessionInfo]
    public let windows: [TmuxWindowInfo]
    public let panes: [TmuxPaneInfo]
    /// A monotonic sequence number, used only to judge newer vs. older.
    ///
    /// A snapshot has **two producers** — `IMuxSession.refreshSnapshot()` pulling directly,
    /// and the reconciler's consumption loop — with no ordering guarantee between them, and the reconciler's
    /// `snapshots` is an unbounded buffer whose consumer (a whole episode rebuild) is slow, so the buffer builds up.
    /// If an older one is applied after a newer one, `visiblePaneID` would step back one,
    /// so the reconcile switches episode and the next snapshot switches back: two full-screen captures plus one visible flicker.
    ///
    /// **Does not take part in equality**: `StateReconciler` uses `snapshot != latest` to decide "content unchanged, do not publish";
    /// counting the sequence number in would make them never equal and defeat the deduplication on the spot.
    public let sequence: UInt64

    /// - Parameter sequence: default 0 = "does not take part in ordering". Hand-built snapshots (tests) all use it,
    ///   so the `>=` criterion of `apply` always holds for them, and ordering never blocks a test's replay.
    public init(sessions: [TmuxSessionInfo], windows: [TmuxWindowInfo], panes: [TmuxPaneInfo],
                sequence: UInt64 = 0) {
        self.sessions = sessions
        self.windows = windows
        self.panes = panes
        self.sequence = sequence
    }

    public static func == (lhs: TmuxSnapshot, rhs: TmuxSnapshot) -> Bool {
        lhs.sessions == rhs.sessions && lhs.windows == rhs.windows && lhs.panes == rhs.panes
    }

    /// Equality on the "stable projection" used by periodic refresh: excludes fields that change with every output — the pane's cursor / VT state bits,
    /// the saved cursor, the mouse modes, and `session_activity` (last activity time). Keeps all session / window
    /// fields, the pane's ID, active, size and rectangle, command, path, title, `pid`, `lastExit`, `errorVisible`.
    ///
    /// Why: while a pane is producing output `cursor_x/y` differs every 3 seconds, so `!=` on the whole snapshot is almost always true,
    /// and the periodic refresh would needlessly run `model.apply` and `reconcileEpisode` every 3 seconds,
    /// and might even briefly overwrite a select-pane the user just did with an earlier-fetched snapshot.
    /// Refreshes triggered by structural events still use full equality; behavior unchanged.
    public func equalsIgnoringVolatile(_ other: TmuxSnapshot) -> Bool {
        guard windows == other.windows, panes.count == other.panes.count,
              sessions.count == other.sessions.count else { return false }
        for (a, b) in zip(sessions, other.sessions) {
            guard a.sessionID == b.sessionID, a.name == b.name, a.path == b.path,
                  a.attachedClients == b.attachedClients else { return false }
        }
        for (a, b) in zip(panes, other.panes) {
            guard a.sessionID == b.sessionID, a.windowID == b.windowID, a.paneID == b.paneID,
                  a.index == b.index, a.isActive == b.isActive,
                  a.width == b.width, a.height == b.height,
                  a.currentPath == b.currentPath, a.currentCommand == b.currentCommand,
                  a.title == b.title, a.panePID == b.panePID, a.lastExit == b.lastExit,
                  a.errorVisible == b.errorVisible,
                  a.rect == b.rect else { return false }
        }
        return true
    }

    public func windows(inSession id: String) -> [TmuxWindowInfo] {
        windows.filter { $0.sessionID == id }.sorted { $0.index < $1.index }
    }

    public func panes(inWindow id: String) -> [TmuxPaneInfo] {
        panes.filter { $0.windowID == id }.sorted { $0.index < $1.index }
    }

    public func pane(_ id: String) -> TmuxPaneInfo? { panes.first { $0.paneID == id } }

    /// The pane grid of a window (design doc §50).
    /// A nonexistent window yields an empty grid rather than nil: callers (the layout view) treat "empty" and
    /// "nonexistent" exactly the same — nothing to draw — and an extra optional would only add a pointless
    /// unwrap at every call site.
    public func grid(inWindow id: String) -> WindowGrid {
        WindowGrid(panes: panes(inWindow: id).map(\.rect))
    }

    public static func fetch(using client: TmuxControlClient) async throws -> TmuxSnapshot {
        // The sequence number is taken **before sending the commands**, using a monotonic clock rather than a shared counter (no shared mutable state,
        // no synchronization needed under Swift 6). Why the criterion holds: tmux processes commands serially,
        // so a list sent later always reads state that is no older, hence "who starts fetching first" is "whose data is older".
        let sequence = DispatchTime.now().uptimeNanoseconds
        async let sessionsResponse = client.run("list-sessions -F \"\(TmuxSessionInfo.format)\"")
        async let windowsResponse = client.run("list-windows -a -F \"\(TmuxWindowInfo.format)\"")
        async let panesResponse = client.run("list-panes -a -F \"\(TmuxPaneInfo.format)\"")
        let (s, w, p) = try await (sessionsResponse, windowsResponse, panesResponse)
        // An error response must throw and not be parsed as data. The body of `%error` is not a format line, and
        // `compactMap(parse)` would drop it wholesale and hand back an **empty array** — so
        // "list-windows failed" and "this server has no window at all" look exactly the same to the caller.
        // `AppModel.apply()` would accept this empty snapshot as is: the session list cleared,
        // the window list cleared, the selection falling back to nil. Silently turning a failure into "everything is gone" is the worst kind.
        // After throwing, the caller's `try?` decides what to do (the semantics of `refreshSnapshot()` are
        // "if it cannot be pulled, keep the previous snapshot unchanged", which is the right degradation).
        try requireSuccess(s, w, p)
        return TmuxSnapshot(
            sessions: s.lines.compactMap(TmuxSessionInfo.parse),
            windows: w.lines.compactMap(TmuxWindowInfo.parse),
            panes: p.lines.compactMap(TmuxPaneInfo.parse),
            sequence: sequence)
    }

    /// Throws if any of the three list commands is answered by tmux with `%error`.
    /// internal rather than private: `fetch` needs a real client to run, while the criterion that "an error response
    /// must not be treated as empty data" is itself pure, and unit tests test it here directly.
    static func requireSuccess(_ responses: CommandResponse...) throws {
        try requireSuccess(responses)
    }

    static func requireSuccess(_ responses: [CommandResponse]) throws {
        guard let failed = responses.first(where: \.isError) else { return }
        throw SnapshotError.commandFailed(command: failed.command, detail: failed.text)
    }

    public enum SnapshotError: Error, Equatable {
        /// tmux answered one of the snapshot's list commands with `%error`.
        /// - Parameter command: the command number in `%begin`/`%error` (the protocol layer gives only this,
        ///   not the command text), to be combined with tmux's error text in detail to locate it.
        case commandFailed(command: Int, detail: String)
    }
}
