import CommandBook
import Foundation
import TmuxCore

public enum LaunchOutcome: Equatable, Sendable {
    case launched(windowID: String)
    case failed(String)
}

/// A newly opened pane.
struct PlacedPane: Equatable {
    let windowID: String
    let paneID: String
    let sessionName: String
}

struct LaunchFailure: Error {
    let message: String
}

extension IMuxSession {
    var isConnected: Bool { client != nil }

    /// Launch item by item per the launch plan (spec §7.1, §7.2). All go through the command pipeline: structural commands use `runDirect` (the new pane's id is needed),
    /// typing the command uses `enqueue` (the same FIFO as later input bytes).
    ///
    /// **Open a shell first, then type the command into it**, not `new-window '<cmd>'`: measured, with the latter the command becomes the pane process directly
    /// (its parent is tmux) and the observer cannot see it (tmux 3.6a). A side benefit: if the command crashes the window is still there and the error is visible;
    /// ↑ reruns it; the command goes into the shell history.
    ///
    /// The values of `-s`, `-c` and `-n` are all expanded as formats (measured: `-s 'a#{session_id}b'` gives `ab`),
    /// so all go through `escapedForCommand`.
    ///
    /// Where it goes (spec 2026-10-24-imux-one-command-one-session-design §2): if the target session has a reusable window
    /// type into it; otherwise **open a new session**, and do not add windows to an existing session — the main area shows only the session's current window,
    /// and an added window can only be found from the left column's child rows (owner report, 2026-10-24: `ngrok http`, `pnpm drizzle…` popped up under `api`).
    /// The exception is restoring from the auto backup (`restoresLayout`): a session that was originally multi-window is rebuilt as it was.
    public func launch(_ items: [LaunchItem]) async -> [UUID: LaunchOutcome] {
        guard client != nil else {
            return Dictionary(uniqueKeysWithValues: items.map { ($0.entryID, .failed(L10n.tr("Not connected to tmux", comment: "Launch failure"))) })
        }
        var outcomes: [UUID: LaunchOutcome] = [:]
        var firstWindow: String?
        // Windows in this batch that have already had a command put in: a command just typed takes a while to become the foreground, and must not be taken as idle and used again by the next item.
        var touched = Set<String>()
        for item in items {
            guard Self.isDirectory(item.cwd) else {
                outcomes[item.entryID] = .failed(L10n.tr("Folder not found: \(item.cwd)", comment: "Launch failure"))
                continue
            }
            let placed: Result<PlacedPane, LaunchFailure>
            var reused = false
            if let target = item.session, let sessionID = model.sessions.first(where: { $0.name == target })?.sessionID {
                if let idle = idleWindow(in: sessionID, for: item, excluding: touched) {
                    placed = .success(idle)
                    reused = true
                } else if item.restoresLayout {
                    placed = await openWindow(in: sessionID, item: item)
                } else {
                    // The target session is running something else: open a new one, named after the command.
                    placed = await openSession(named: ownSessionName(for: item), item: item)
                    await refreshSnapshot()   // later items must be able to find this session in model.sessions
                }
            } else {
                // If the target session is gone, rebuild it under its original name; with no target (added manually, external terminal) name it after the command.
                placed = await openSession(named: item.session ?? ownSessionName(for: item), item: item)
                await refreshSnapshot()
            }
            switch placed {
            case .failure(let failure):
                outcomes[item.entryID] = .failed(failure.message)
            case .success(let pane):
                touched.insert(pane.windowID)
                if !item.command.isEmpty {
                    // A reused shell may have a half-typed line without Enter: Ctrl-C first to clear it (the same approach as `ShellHookReloader`, independent of key bindings).
                    if reused { enqueue("send-keys -t \(pane.paneID) C-c") }
                    typeCommand(item.command, into: pane.paneID)
                }
                outcomes[item.entryID] = .launched(windowID: pane.windowID)
                if firstWindow == nil { firstWindow = pane.windowID }
            }
        }
        await refreshSnapshot()
        // A batch launch does not grab focus one by one; only when nothing was selected to begin with does it switch to the first launched window (spec §7.2).
        if model.selectedSessionID == nil, let firstWindow { try? await select(windowID: firstWindow) }
        return outcomes
    }

    /// A window in the target session whose name matches (this command's window name, or the origin window name the command book remembers), with only one pane,
    /// idle at the prompt, and the same directory: after the command stops the window is still there (after Ctrl-C), and on relaunch it is typed back here.
    /// "Idle" is judged by `isIdleShell` (the foreground is a shell with no process beneath it, see `CommandBookCoordinator.start`);
    /// when it is not injected there is no reuse and a new one is opened as before. A different directory is not reused either: it would either rewrite the command (`cd … &&` into history) or run in the wrong place.
    func idleWindow(in sessionID: String, for item: LaunchItem, excluding touched: Set<String>) -> PlacedPane? {
        guard let isIdleShell, let snapshot = model.snapshot,
              let sessionName = model.sessions.first(where: { $0.sessionID == sessionID })?.name else { return nil }
        for window in snapshot.windows(inSession: sessionID)
        where (window.name == item.windowName || window.name == item.reuseWindowName)
            && !touched.contains(window.windowID) {
            let panes = snapshot.panes(inWindow: window.windowID)
            guard panes.count == 1, let pane = panes.first, isIdleShell(pane),
                  Self.samePath(pane.currentPath, item.cwd) else { continue }
            return PlacedPane(windowID: window.windowID, paneID: pane.paneID, sessionName: sessionName)
        }
        return nil
    }

    /// `/var/…` and `/private/var/…` count as the same directory: tmux reports the resolved path.
    nonisolated static func samePath(_ a: String, _ b: String) -> Bool {
        func resolved(_ path: String) -> String {
            guard let real = realpath(path, nil) else { return path }
            defer { free(real) }
            return String(cString: real)
        }
        return a == b || resolved(a) == resolved(b)
    }

    /// The name of a newly opened session: the window name sanitized (`.`, `:` → `_`) and then deduplicated against existing ones.
    func ownSessionName(for item: LaunchItem) -> String {
        LaunchPlanner.uniqueSessionName(LaunchPlanner.sessionName(for: item.windowName),
                                        existing: Set(model.sessions.map(\.name)))
    }

    private func openWindow(in sessionID: String, item: LaunchItem) async -> Result<PlacedPane, LaunchFailure> {
        // The user field (session name) goes in the last cell of the format and is split a limited number of times (CLAUDE.md invariant).
        let command = "new-window -a -t '\(sessionID):{end}' -c \"\(escapedForCommand(item.cwd))\" "
            + "-n \"\(escapedForCommand(item.windowName))\" -P -F '#{window_id} #{pane_id} #{session_name}'"
        let response = await runDirect(command)
        if let notice = failureNotice(L10n.tr("Starting \(item.windowName)", comment: "Action name in failure notices"), response) {
            return .failure(LaunchFailure(message: notice))
        }
        return Self.parsePlaced(response)
    }

    private func openSession(named name: String, item: LaunchItem) async -> Result<PlacedPane, LaunchFailure> {
        let start = Self.sessionStart(item)
        var command = "new-session -d -P -F '#{window_id} #{pane_id} #{session_name}'"
        command += " -s \"\(escapedForCommand(name))\""
        command += " -c \"\(escapedForCommand(start))\" -n \"\(escapedForCommand(item.windowName))\""
        let response = await runDirect(command)
        if let notice = failureNotice(L10n.tr("Starting \(item.windowName)", comment: "Action name in failure notices"), response) {
            return .failure(LaunchFailure(message: notice))
        }
        let placed = Self.parsePlaced(response)
        if case .success(let pane) = placed, start != item.cwd { await moveShell(pane.paneID, to: item.cwd) }
        return placed
    }

    /// The start directory of the new session (`#{session_path}`): when restoring from the auto backup it is the original one, so the sidebar grouping matches what it was before;
    /// when the directory is gone, fall back to `cwd`.
    nonisolated static func sessionStart(_ item: LaunchItem) -> String {
        guard let path = item.sessionPath, !path.isEmpty, isDirectory(path) else { return item.cwd }
        return path
    }

    /// The start directory differs from the first window's directory: restart the shell of this just-built pane and move it to the window's own directory.
    /// The pane was just built and has nothing in it, so restarting loses nothing; `new-session` has no way to set the two directories separately (tmux 3.6a).
    /// Go through `runDirect` and wait for the reply, so the commands typed afterwards land in the new shell.
    func moveShell(_ paneID: String, to cwd: String) async {
        _ = await runDirect("respawn-pane -k -t \(paneID) -c \"\(escapedForCommand(cwd))\"")
    }

    static func parsePlaced(_ response: CommandResponse?) -> Result<PlacedPane, LaunchFailure> {
        guard let line = response?.lines.first else {
            return .failure(LaunchFailure(message: L10n.tr("tmux didn't report where the new window is", comment: "Launch failure")))
        }
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count == 3 else {
            return .failure(LaunchFailure(message: L10n.tr("Couldn't understand tmux's reply: \(line)", comment: "Launch failure")))
        }
        return .success(PlacedPane(windowID: parts[0], paneID: parts[1], sessionName: parts[2]))
    }

    /// Goes through `enqueue`: the same FIFO as later input bytes. The command text is sent in hexadecimal, bypassing tmux's command parsing.
    func typeCommand(_ command: String, into paneID: String) {
        enqueue(TmuxInput.textCommand(command, pane: paneID))
        enqueue(TmuxInput.keyCommand(.enter, pane: paneID))
    }

    nonisolated static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
