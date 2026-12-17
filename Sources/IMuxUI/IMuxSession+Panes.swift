import Foundation
import TmuxCore

/// The GUI's split direction. Uses Right/Down rather than vertical/horizontal — the latter always has an ambiguity between
/// "the direction the divider runs" and "the direction it cuts"
/// (iTerm2's "Split Vertically" means a left-right split, a victim of exactly this ambiguity).
public enum SplitDirection: Sendable, Equatable {
    case right
    case down

    var flag: String {
        switch self {
        case .right: "-h"
        case .down: "-v"
        }
    }
}

// MARK: - Pane operations (design doc §5 / §50)

extension IMuxSession {
    /// Zoom / restore the focused pane. `resize-pane -Z` is itself a toggle: when the window is already zoomed it restores.
    /// The state is not stored in iMux: the result comes back through the flags of `%layout-change` (`applyLayout`).
    /// With only one pane nothing is sent — tmux 3.3's `window_zoom` returns -1 directly for a single pane, so sending would be wasted.
    public func toggleZoom(in group: PaneGroupController? = nil) {
        let group = group ?? paneGroup
        guard group.paneIDs.count > 1, let focused = group.focusedPaneID else { return }
        enqueue("resize-pane -Z -t \(focused)")
    }

    /// Move focus with the arrow keys while zoomed: the neighbors are hidden, so tmux must be made to restore on the spot.
    ///
    /// Normally focus is lazy (design §58, `select-pane` is sent only when input comes); here we make an exception and send immediately:
    /// a `select-pane` without -Z makes tmux cancel zoom (measured on tmux 3.6a); on an already restored
    /// window sending it again merely selects — unlike `resize-pane -Z` it is not a toggle, so it cannot collide with another client into the opposite state.
    public func leaveZoom(focusing paneID: String) {
        guard paneGroup.zoomedPaneID != nil else { return }
        enqueue("select-pane -t \(paneID)")
    }

    /// Give GUI focus to a pane — the entry points other than `moveFocus` (port jump, split) all go through here.
    ///
    /// When the target is hidden by zoom, have tmux restore first: `PaneGroupController.apply` forces focus only at the moment the zoomed target **changes**
    /// (4ef67fb), and after that focus landing on a hidden pane is not corrected again,
    /// so keys the user types go into an invisible pane. The zoom state still lives only in tmux: the mirror is not changed here,
    /// and the restore is brought back by the `%layout-change` that `select-pane` triggers.
    public func focusPane(_ paneID: String) {
        if paneGroup.isHidden(paneID) { leaveZoom(focusing: paneID) }
        paneGroup.focus(paneID)
    }

    /// Split. The new pane inherits the target pane's working directory and takes over GUI focus.
    public func splitPane(_ paneID: String, _ direction: SplitDirection) async {
        let windowID = model.snapshot?.pane(paneID)?.windowID
        let before: Set<String> = {
            guard let windowID, let snapshot = model.snapshot else { return [] }
            return Set(snapshot.panes(inWindow: windowID).map(\.paneID))
        }()

        var command = "split-window \(direction.flag) -t \(paneID)"
        if let path = await paneCurrentPath(paneID) {
            command += " -c \"\(escapedForCommand(path))\""
        }
        let response = await runDirect(command)
        if let notice = failureNotice(L10n.tr("Splitting", comment: "Action name in failure notices"), response) {
            model.setNotice(notice)
            return
        }
        await refreshSnapshot()

        guard let windowID else { return }
        // Immediately wire the new pane into the group, not waiting for the reconciliation round — the user clicked split, so the screen should appear.
        // Idempotent: the reconciler runs again later on the same snapshot and gets "no delta".
        syncGroup(windowID: windowID)

        // The new pane takes over focus (tmux also sets it to active, so the two sides agree).
        // **Only a split we initiated ourselves grabs focus**: when an external client splits, the local focus must
        // stay put (§58.1 D1, looking is not selecting); that path goes through reconciliation and not here.
        guard let created = model.snapshot?.panes(inWindow: windowID)
            .map(\.paneID).first(where: { !before.contains($0) }) else { return }
        focusPane(created)
    }

    /// Close a pane.
    ///
    /// The last pane in a group being closed = this window is gone, and the fallback and episode switch are left to
    /// reconciliation (`kill-pane` is a structural event).
    /// **The confirmation dialog is not here**: this only sends the command, and "whether to ask" is decided by the caller
    /// (the `WindowCloseGuard` chain); mixing the two would leave the command layer unable to be unit tested.
    public func closePane(_ paneID: String) async {
        let response = await runDirect("kill-pane -t \(paneID)")
        if let notice = failureNotice(L10n.tr("Closing the pane", comment: "Action name in failure notices"), response) {
            model.setNotice(notice)
            return
        }
        await refreshSnapshot()
    }

    /// A divider drag lands: set a pane's width or height to an absolute value.
    ///
    /// All three decisions have measured evidence:
    /// - **Absolute value rather than `-L/-R <delta>`**: a drag produces a string of increments, and absolute values do not accumulate error.
    /// - **`enqueue` rather than `runDirect`**: measured, going out of range reports no error (`resize-pane -t %0 -x 80`
    ///   in an 80-column split window silently squeezes the neighbor to 1 column), so there is no error to hook up, and no need to wait for a reply.
    /// - **Pick any pane on either side of the divider segment as the target**: measured, `resize-pane -t %0 -x 40` also moves
    ///   %2, which shares %0's right boundary — tmux operates on the **layout cell** the pane is in,
    ///   not on a single pane. So we do not need to know that tree.
    public func resizePane(_ paneID: String, axis: PaneDividerAxis, to size: Int) {
        guard size > 0 else { return }
        enqueue("resize-pane -t \(paneID) \(axis == .column ? "-x" : "-y") \(size)")
    }

    /// Read a pane's working directory right now.
    ///
    /// Why a dedicated trip rather than two easier routes — both were measured to be traps:
    ///
    /// 1. **The `currentPath` in the snapshot cannot be used**: it goes through server-side sanitizing
    ///    (`TmuxFormat.sanitized` replaces `|` with `_`, see `TmuxState`),
    ///    so a directory really named `a|b` would be read as `a_b`, and the new pane would land on a nonexistent
    ///    path — or worse, in another directory that happens to exist.
    /// 2. **`-c '#{pane_current_path}'` cannot be handed straight to `split-window`**:
    ///    measured, the format's expansion context is tmux's **active pane**, not the `-t` target.
    ///    Under D1 lazy focus the two are often not the same (we send `select-pane` only before input),
    ///    so the new pane would open in "the directory tmux thinks you are in". Measured: with active %0 in dirA and
    ///    target %1 in dirB, the new pane of `split-window -v -t %1 -c '#{pane_current_path}'`
    ///    landed in **dirA**.
    ///
    /// A command that carries its own `-t` has that as the expansion context — the only form that can specify a pane precisely.
    /// - Returns: `nil` = unreadable (the pane just vanished / the connection dropped); the caller passes no `-c`
    ///   and falls back to tmux's default directory. Better to land in the default directory than to build a pane with a wrong path.
    func paneCurrentPath(_ paneID: String) async -> String? {
        guard let response = await runDirect(
            "display-message -p -t \(paneID) '#{pane_current_path}'"),
            !response.isError else { return nil }
        let path = response.lines.first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return path.isEmpty ? nil : path
    }

    /// A path entering a tmux command string must pass two layers, and missing either goes wrong:
    /// - `formatEscape` (`#` → `##`): the argument of `-c` **gets format-expanded** (exactly the mechanism measured in item 2
    ///   above), and a directory named `#{foo}` without escaping would be expanded into something else,
    ///   while `#(...)` would directly **execute a shell command**.
    /// - `shellEscape`: then wrap in double quotes to neutralize spaces and quotes.
    ///
    /// The order follows the general rule of inside first and then outside, the same technique as `renameSession`.
    func escapedForCommand(_ path: String) -> String {
        TmuxInput.shellEscape(TmuxInput.formatEscape(path))
    }
}
