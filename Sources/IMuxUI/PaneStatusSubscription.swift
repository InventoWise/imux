import Foundation
import TmuxCore

/// When any pane's foreground command or `@imux_exit` changes, have tmux push a `%subscription-changed`,
/// so the sidebar icons and status markers refresh within 1 second.
///
/// Why it is needed: neither change has a tmux event of its own.
/// - `pane_current_command`: when a window has automatic-rename on, tmux pushes `%window-renamed` along the way,
///   but `new-window -n` / `new-session -n` / `rename-window` all turn it off (the command book launches with `-n` too),
///   and nearly every window on the user's server is like that. The user's window names must not be touched, so automatic-rename is left alone.
/// - `@imux_exit`: the shell hook writes it with `set-option -p`, and `set-option` produces no control-mode event (measured on 3.6a).
/// Without a subscription both can only wait for the timed refresh every 3 seconds.
///
/// Why a format subscription (`refresh-client -B`) rather than "throttled refresh on `%output`":
/// - a background session's `%output` is not pushed to the control client at all (spec 2026-10-16 §2), so that path only covers the window being viewed;
/// - the comparison happens in the server once per second, **no event when the value is unchanged**, zero load on the iMux side; only a change triggers one `list-*`,
///   the same reconcile path as one triggered by `%window-renamed`.
///
/// Coverage: an empty `what` = session-level subscription, but the `#{S:…}` loop in the format walks **all** sessions,
/// so background sessions are covered too (`%*` only covers the attached session).
///
/// Measured (tmux 3.6a, isolated server, two windows started with `-n`): send-keys in a background / current session
/// to receiving the notification took 0.04–0.76s (waiting for the next per-second tick), `set-option -p @imux_exit` to notification 0.51s; zero notifications when idle.
///
/// Blind spot: the server compares only once per second, so a command that does not live through one tick is invisible (the value is shell before and after).
/// If it happens to be seen by the 3-second timed refresh, the icon waits for the next timed refresh to change back. A short command's failure is still flagged promptly:
/// the hook-written `@imux_exit` changed.
///
/// Warning: in the loop format `#{P:a,b}` the comma is the separator for "use b for the active pane", so separating items with a comma makes
/// the active pane's value entirely empty (measured: the value was always an empty string). Hence items are separated by spaces.
enum PaneStatusSubscription {
    static let name = "imux-panes"

    /// The value is only used for the server to decide "changed or not"; iMux does not parse it (the snapshot is the data source).
    /// Adding or removing a pane also changes this value, and is merged with the structural events arriving at the same time by the reconcile debounce.
    /// `@imux_exit` is resolved as a pane option inside the pane loop (measured: it picks up the value written by `set-option -p`).
    /// The trailing error flag (`PaneErrorOutput`, 0 / 1): a running program printing an error line produces no event at all,
    /// so the server has to search the visible area once per second; 0 / 1 rather than a row number, so the value does not change while output scrolls and no needless notifications are pushed.
    static let command =
        "refresh-client -B '\(name)::#{S:#{W:#{P:#{pane_id}=#{pane_current_command}:#{@imux_exit}:\(PaneErrorOutput.format) }}}'"
}
