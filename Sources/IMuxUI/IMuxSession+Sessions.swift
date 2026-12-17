import Foundation
import TmuxCore

// MARK: - Session operations (the context menu of design doc §29)

/// Same shape as `+Windows` / `+Panes`: get the reply via `runDirect`, and failures surface through `failureNotice`
/// as `model.setNotice`. **The confirmation dialog is not here**: "whether to ask" is the view's business,
/// and mixing it in would make the command layer untestable.
extension IMuxSession {
    /// Rename a session. An empty string is ignored: clearing the rename field must not wipe the name.
    public func renameSession(_ sessionID: String, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Two escape layers: tmux first parses the command string, then expands the format,
        // so patch the inner layer first (`formatEscape`'s `##`) and then the outer (`shellEscape`).
        // With only the outer layer, a name like `#(rm -rf ~)` would be **executed** by tmux as a shell command
        // (Phase 2 measured on a live instance that `#(echo PWNED)` really ran).
        let escaped = TmuxInput.shellEscape(TmuxInput.formatEscape(trimmed))
        let oldName = model.sessions.first { $0.sessionID == sessionID }?.name
        let response = await runDirect("rename-session -t \(sessionID) \"\(escaped)\"")
        if let notice = failureNotice(L10n.tr("Renaming", comment: "Action name in failure notices"), response) {
            model.setNotice(notice)
            return
        }
        await refreshSnapshot()
        // The per-session command history follows the rename (spec 2026-10-24-imux-per-session-history-design §3.1).
        // Use the new name tmux returned: it replaces `.` and `:` with `_`, and the file name must match the session name the hook asks for.
        if let oldName, let newName = model.sessions.first(where: { $0.sessionID == sessionID })?.name {
            SessionHistory.rename(root: SessionHistory.root(), socket: socketName, from: oldName, to: newName)
        }
    }

    /// Change the session's start directory (`#{session_path}`) to `path`: the sidebar grouping follows, and windows
    /// opened afterward also start from here.
    ///
    /// Only `attach-session -c` can change it in tmux. **Only do it for the session the control connection is attached to right now**:
    /// doing it for another session switches the control connection over (measured in tmux 3.6a control mode: after `attach-session -t b -c /var`
    /// comes `%session-changed $1 b` and `client_session` becomes b); for the session it is attached to it only sends one `%session-changed`
    /// for the same session, refreshing the structure once, with no side effect.
    /// `-c` goes through format expansion, so it needs the same two escape layers as rename.
    public func adoptDirectory(_ path: String, for sessionID: String) async {
        guard sessionID == attachedSessionID, !path.isEmpty else { return }
        let escaped = TmuxInput.shellEscape(TmuxInput.formatEscape(path))
        let response = await runDirect("attach-session -t \(sessionID) -c \"\(escaped)\"")
        if let notice = failureNotice(L10n.tr("Regrouping", comment: "Action name in failure notices"), response) {
            model.setNotice(notice)
            return
        }
        await refreshSnapshot()
    }

    /// Disconnect the terminals attached to this session **elsewhere**, keeping ourselves.
    ///
    /// **Never use `detach-client -s <session>`**: it disconnects
    /// all clients on that session, including our own control connection: the user clicks "Kick other terminals"
    /// and iMux dies first. We must recognize ourselves first, then kick one by one.
    ///
    /// T0 measured (two control clients): read ourselves as `client-16839`,
    /// after `detach-client -t client-13889` we could still send commands and the other side's stream
    /// ended with `%exit`: `-t` is exact.
    public func detachOtherClients(from sessionID: String) async {
        // **If we cannot recognize ourselves, do nothing** (fail closed). This is not defensive redundancy:
        // kicking without recognizing ourselves counts ourselves among the "other terminals" and kicks us offline,
        // which is exactly what this method exists to avoid.
        guard let selfName = await ownClientName() else {
            model.setNotice(L10n.tr("Detaching other terminals failed: couldn't identify this connection", comment: "Notice"))
            return
        }
        let others = await clientNames(in: sessionID).filter { $0 != selfName }
        guard !others.isEmpty else { return }

        for client in others {
            let response = await runDirect("detach-client -t \(client)")
            if let notice = failureNotice(L10n.tr("Detaching other terminals", comment: "Action name in failure notices"), response) {
                model.setNotice(notice)
                return
            }
        }
        await refreshSnapshot()
    }

    /// Kill a session (§29: "stop all programs in it").
    ///
    /// The caller is responsible for confirming first: for criteria and wording see `SessionKillPlan` and the view layer.
    /// Create a new tmux session, returning **the name tmux gave it** on success.
    ///
    /// **No `-s`.** The name is left to tmux's default numbering (`0`, `1`, `2`…), not chosen by us.
    /// That way we need not avoid existing session names ourselves.
    ///
    /// **Use `-P -F` to have tmux print the name back, instead of diffing snapshots.** A diff (comparing the
    /// session sets before/after creation) catches the wrong one when another client creates a session at the same time; `-P` prints the newly created target and
    /// `-F` restricts the output to `session_name`: the exact, race-free way.
    ///
    /// **Send the command over the existing control connection; do not spawn a new tmux process.**
    /// The note at the top of `TmuxLocale`, "if `new-session` is ever added, this side effect needs re-evaluation",
    /// is about something else: it worries about **our client starting the server itself**, in which case the server would
    /// inherit the `LC_CTYPE` we inject, and every pane afterward would carry it. Here the server is already running
    /// (if not, `client` is nil and the command simply fails), so that path is never reached.
    ///
    /// `-d` does not attach: we are already attached to another session, this command only creates the thing,
    /// and switching over is the caller's business.
    ///
    /// When `cwd` is nil (⌘T, sidebar "New session"), no `-c`: the start directory is left to tmux's default; when a control client
    /// is attached to a session, tmux uses **that session's start directory** (`server_client_get_cwd`),
    /// not the client process's cwd (measured on tmux 3.8: attached to a session whose start directory is `/usr/share` with the client cwd
    /// `/var`, the new session landed in `/usr/share`). So a session created with ⌘T lands in the group of the currently selected session.
    /// **This is a deliberate non-decision**: "a new session starts from the current pane's cwd" is a different product choice,
    /// nobody asked for it, and it would make "new" behave differently depending on which block you happen to be looking at.
    /// When `cwd` is given (the "+" on a sidebar group header), pass `-c`: the new session's `session_path` is that,
    /// so it lands in the same group (`SessionSection`).
    @discardableResult
    public func newSession(cwd: String? = nil) async -> String? {
        var command = "new-session -d -P -F '#{session_name}'"
        if let cwd { command += " -c \"\(escapedForCommand(cwd))\"" }
        let response = await runDirect(command)
        if let notice = failureNotice(L10n.tr("Creating the session", comment: "Action name in failure notices"), response) {
            model.setNotice(notice)
            return nil
        }
        guard let name = response?.lines.first?
            .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            model.setNotice(L10n.tr("New session: tmux didn't report its name", comment: "Notice"))
            return nil
        }
        await refreshSnapshot()
        // Confirm against the snapshot that it really exists: if the command succeeded but the snapshot lacks it, our understanding of the name
        // differs from tmux's, and the name must not be handed to the caller to `reveal`: it cannot be
        // resolved in the model, and the caller would be left with a name that can never be selected.
        guard model.sessions.contains(where: { $0.name == name }) else {
            model.setNotice(L10n.tr("New session: the command succeeded, but \(name) isn't in the snapshot", comment: "Notice"))
            return nil
        }
        return name
    }

    public func killSession(_ sessionID: String) async {
        guard let snapshot = model.snapshot,
              let plan = SessionKillPlan.plan(sessionID: sessionID, snapshot: snapshot,
                                              attachedSessionID: attachedSessionID)
        else { return }

        // Move out first: move the control client off the session about to be killed. Going through `select(sessionID:)`
        // rather than a bare `switch-client` keeps `attachedSessionID` updated too.
        //
        // The connection itself no longer depends on this step: `DetachOnDestroy` turned detach-on-destroy off.
        // Measured: without this step there is also no `%exit`, tmux itself moves the client to a surviving session,
        // only `attachedSessionID` stays on the dead session until the next episode's
        // `attach` corrects it. It is kept because that change is conditional (`suppress` does not change it if the original value cannot be read),
        // and this step does not depend on it.
        //
        // The survivor is picked by name by `SessionKillPlan`, and `select(sessionID:)` switches straight to it.
        if let target = plan.switchToBefore {
            try? await select(sessionID: target)
        }

        let response = await runDirect("kill-session -t \(sessionID)")
        // Killing the last session drops the control connection, so `runDirect` mostly returns nil.
        // That is **not** a failure: it is the expected outcome, and the `%exit` path will bring up the recovery panel.
        // So nil is reported as an error here only when "other sessions remain".
        let killedLast = plan.switchToBefore == nil && attachedSessionID == sessionID
        if !killedLast, let notice = failureNotice(L10n.tr("Killing the session", comment: "Action name in failure notices"), response) {
            model.setNotice(notice)
            return
        }
        await refreshSnapshot()
    }

    // MARK: - Client name

    /// The name of our own control connection.
    ///
    /// In control mode the context of `display-message -p` is the client that sent the command
    /// (T0 measured it returns `client-<pid>`), so no extra way of locating is needed.
    func ownClientName() async -> String? {
        guard let response = await runDirect("display-message -p '#{client_name}'"),
              !response.isError else { return nil }
        let name = response.lines.first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }

    func clientNames(in sessionID: String) async -> [String] {
        guard let response = await runDirect(
            "list-clients -t \(sessionID) -F '#{client_name}'"),
            !response.isError else { return [] }
        return response.lines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Replace what is already typed on the pane's command line with one command (title bar history dropdown, file browser double-click and right-click commands,
    /// owner decisions 2026-10-24 / 10-26: it used to insert at the cursor, splicing onto a half-typed command). First Ctrl-E Ctrl-U clears the whole line: under zsh / bash default (emacs) bindings that is
    /// "to end of line, delete to start of line", unlike Ctrl-C it leaves no `^C` and a fresh prompt line on screen; under vi bindings Ctrl-U only deletes to the start of line.
    /// Then paste (`paste-buffer -p`): when the shell has bracketed paste on, a multi-line command is filled in whole and not executed line by line.
    /// `run` = press Return after filling. All go through the pipe's FIFO, so ordering is guaranteed.
    func insertCommand(_ command: String, pane: String, run: Bool) {
        enqueue("send-keys -t \(pane) C-e C-u")
        for line in TmuxInput.pasteCommands(command, pane: pane) { enqueue(line) }
        if run { enqueue(TmuxInput.keyCommand(.enter, pane: pane)) }
    }
}
