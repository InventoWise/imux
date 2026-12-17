import CommandBook
import Foundation
import TmuxCore

// MARK: - Window operations (§4 command mapping)

/// Window-level navigation and D1 lazy focus, plus the sidebar window sub-row context actions (rename / close / move to its own session,
/// spec 2026-10-24-imux-one-command-one-session-design §3), plus the failure-notice wording shared by the `+*.swift` files
/// (`failureNotice`). The only `new-window` iMux sends itself is restoring from the auto backup (`IMuxSession+Launch.swift`).
extension IMuxSession {
    /// View a window: shared by the sidebar sub-row and ⇧⌘[ / ].
    /// Across sessions, first write the session half as a pair (`reveal`), then start the episode.
    public func show(windowID: String) async {
        if let sid = model.snapshot?.windows.first(where: { $0.windowID == windowID })?.sessionID,
           sid != model.selectedSessionID {
            reveal(sessionID: sid)
        }
        try? await select(windowID: windowID)
    }

    /// Rename a window. An empty string is ignored; the two escape layers are the same as `renameSession` (first the format's `##`, then the command string's quotes).
    public func renameWindow(_ windowID: String, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let escaped = TmuxInput.shellEscape(TmuxInput.formatEscape(trimmed))
        let response = await runDirect("rename-window -t \(windowID) \"\(escaped)\"")
        if let notice = failureNotice(L10n.tr("Renaming", comment: "Action name in failure notices"), response) {
            model.setNotice(notice)
            return
        }
        await refreshSnapshot()
    }

    /// Close a window (`kill-window`). Whether to ask first is the caller's business (sidebar: ask only if a program is running inside).
    public func closeWindow(_ windowID: String) async {
        let response = await runDirect("kill-window -t \(windowID)")
        if let notice = failureNotice(L10n.tr("Closing the window", comment: "Action name in failure notices"), response) {
            model.setNotice(notice)
            return
        }
        await refreshSnapshot()
    }

    /// Move a window into its own session, then switch to it. tmux has no "window becomes a session" command:
    /// first create a placeholder session (name = window name, sanitized, deduplicated), `move-window` moves the window in, then the placeholder window is closed.
    /// `move-window -t '$id:'` puts it in the next free slot, so it does not collide with the placeholder window's index.
    public func moveWindowToNewSession(_ windowID: String) async {
        guard let snapshot = model.snapshot,
              let window = snapshot.windows.first(where: { $0.windowID == windowID }) else { return }
        let action = L10n.tr("Moving the window", comment: "Action name in failure notices")
        let name = LaunchPlanner.uniqueSessionName(LaunchPlanner.sessionName(for: window.name),
                                                   existing: Set(model.sessions.map(\.name)))
        let cwd = model.activePane(inWindow: windowID)?.currentPath ?? NSHomeDirectory()
        let created = await runDirect("new-session -d -P -F '#{window_id} #{session_id}' -s \"\(escapedForCommand(name))\" "
                                      + "-c \"\(escapedForCommand(cwd))\"")
        if let notice = failureNotice(action, created) { model.setNotice(notice); return }
        let parts = created?.lines.first?.split(separator: " ").map(String.init) ?? []
        guard parts.count == 2 else {
            model.setNotice(L10n.tr("\(action) failed", comment: "Failure notice; argument is an action name"))
            return
        }
        let moved = await runDirect("move-window -s \(windowID) -t '\(parts[1]):'")
        if let notice = failureNotice(action, moved) {
            model.setNotice(notice)
            _ = await runDirect("kill-session -t '\(parts[1])'")   // do not leave an empty placeholder session behind
            await refreshSnapshot()
            return
        }
        _ = await runDirect("kill-window -t \(parts[0])")
        await refreshSnapshot()
        await show(windowID: windowID)
    }

    /// Turn the result of one `runDirect` into a one-sentence failure notice for the user.
    ///
    /// internal rather than private: `+Panes` (split / kill), `+Sessions`, `+Launch`
    /// use the same wording (same kind of action, same two failures); writing one copy each would eventually diverge into two phrasings.
    /// - Returns: `nil` = success, no notice needed; otherwise an assembled sentence that the caller
    ///   hands straight to `model.setNotice`. `response` being `nil` (the round trip itself failed, e.g. the connection
    ///   is gone) and `isError` (tmux knows the command but cannot execute it, e.g. the target does not exist)
    ///   are two different failures, each given understandable wording; no further grading is done,
    ///   the full error taxonomy is a Phase 4 matter.
    func failureNotice(_ action: String, _ response: CommandResponse?) -> String? {
        guard let response else {
            return L10n.tr("\(action) failed: the connection to tmux may be lost", comment: "Failure notice; argument is an action name")
        }
        guard response.isError else { return nil }
        let reason = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return reason.isEmpty ? L10n.tr("\(action) failed", comment: "Failure notice; argument is an action name")
            : L10n.tr("\(action) failed: \(reason)", comment: "Failure notice; argument is an action name")
    }

    /// D1 lazy focus: before input, pull tmux's focus to where we are looking.
    ///
    /// **Two commands, both required.** T0 measured: `select-pane -t %id` only changes the active pane **within its own
    /// window** and the current window does not move: the target pane is in @2,
    /// the current window is @1, and after sending it the current is still @1, only @2's active pane
    /// changed from %5 to %6. Assuming "sending select-pane is enough" leaves tmux's current window
    /// stuck elsewhere forever, and every semantic that depends on the active window (activity flags,
    /// the insertion position of `new-window`) goes wrong with it.
    ///
    /// Compare live instead of using a flag (spec §5): external clients can change these two at any time, and a flag would rot.
    /// The command must go through `enqueue`: the re-select and the input bytes that follow share one FIFO,
    /// so "re-select first, then send bytes" is guaranteed; `client.run` is a different path, and the two have no ordering.
    ///
    /// The snapshot only updates once tmux pushes an event, and the few keys typed in between each re-select again.
    /// It is idempotent and cheap (running the same command again has no side effects), not worth introducing a flag
    /// "already re-selected" that could rot.
    func selectFocusIfNeeded() {
        guard let sid = model.selectedSessionID, let wid = model.selectedWindowID else { return }
        if model.activeWindow(in: sid)?.windowID != wid {
            enqueue("select-window -t \(wid)")
        }
        guard let focused = paneGroup.focusedPaneID,
              model.activePane(inWindow: wid)?.paneID != focused else { return }
        enqueue("select-pane -t \(focused)")
    }
}
