import Testing
@testable import IMuxUI
@testable import TmuxCore

@Suite("Kill-session plan")
struct SessionKillPlanTests {
    private func snapshot(sessions: [String], windowsPerSession: [String: [(String, String)]])
        -> TmuxSnapshot {
        var s: [TmuxSessionInfo] = []
        var w: [TmuxWindowInfo] = []
        var p: [TmuxPaneInfo] = []
        var wid = 0
        var pid = 0
        for sid in sessions {
            s.append(TmuxSessionInfo(sessionID: sid, name: String(sid.dropFirst()),
                                     attachedClients: 1, activity: 0))
            for (index, entry) in (windowsPerSession[sid] ?? []).enumerated() {
                let windowID = "@\(wid)"; wid += 1
                w.append(TmuxWindowInfo(sessionID: sid, windowID: windowID, index: index,
                                        name: entry.0, isActive: index == 0, layout: ""))
                p.append(TmuxPaneInfo(
                    sessionID: sid, windowID: windowID, paneID: "%\(pid)", index: 0,
                    isActive: true, width: 80, height: 24, currentPath: "/tmp",
                    currentCommand: entry.1, title: "", cursorX: 0, cursorY: 0,
                    alternateOn: false, wrap: true, cursorVisible: true, insertMode: false,
                    applicationCursorKeys: false, applicationKeypad: false, originMode: false,
                    scrollRegion: 0...23, savedCursorX: nil, savedCursorY: nil,
                    mouseMode: .off, mouseSGR: false,
                    left: 0, top: 0, right: 79, bottom: 23))
                pid += 1
            }
        }
        return TmuxSnapshot(sessions: s, windows: w, panes: p)
    }

    private var twoSessions: TmuxSnapshot {
        snapshot(sessions: ["$0", "$1"],
                 windowsPerSession: ["$0": [("node", "node"), ("zsh", "zsh")],
                                     "$1": [("ssh", "ssh")]])
    }

    /// Whether to move away first (`switchToBefore`):
    /// - Killing the one currently connected: move to another session first. Without moving, `kill-session` takes our
    ///   own control connection with it: the user sees "clicked kill and the whole app disconnected";
    /// - Killing another session: no need to move;
    /// - The last session: there is nowhere else to go, so no move; accept the disconnect and go to the recovery panel.
    struct SwitchCase: Sendable, CustomTestStringConvertible {
        let testDescription: String
        /// true = only the one session `$0`; false = `twoSessions`.
        let onlyOne: Bool
        let killing: String
        let expected: String?
    }

    @Test("Whether to move away before killing a session", arguments: [
        SwitchCase(testDescription: "Kill the one currently connected: move to another session first",
                   onlyOne: false, killing: "$0", expected: "$1"),
        SwitchCase(testDescription: "Kill another session: no need to move",
                   onlyOne: false, killing: "$1", expected: nil),
        SwitchCase(testDescription: "The last session: no move, accept the disconnect",
                   onlyOne: true, killing: "$0", expected: nil),
    ])
    func switchBeforeKilling(_ c: SwitchCase) throws {
        let snap = c.onlyOne
            ? snapshot(sessions: ["$0"], windowsPerSession: ["$0": [("zsh", "zsh")]])
            : twoSessions
        let plan = try #require(SessionKillPlan.plan(
            sessionID: c.killing, snapshot: snap, attachedSessionID: "$0"))
        #expect(plan.switchToBefore == c.expected)
    }

    /// The landing spot must be **deterministic**: if it depended on snapshot array order, "clicking kill twice lands on different sessions"
    /// would be a weirdness users notice, and that order comes from tmux's reply and is not guaranteed stable.
    @Test("The landing spot after moving is sorted by name, independent of snapshot order")
    func switchTargetIsDeterministic() throws {
        let forward = snapshot(sessions: ["$0", "$1", "$2"],
                               windowsPerSession: ["$0": [("a", "zsh")],
                                                   "$1": [("b", "zsh")],
                                                   "$2": [("c", "zsh")]])
        // The same three sessions, with the array order reversed
        let reversed = TmuxSnapshot(sessions: forward.sessions.reversed(),
                                    windows: forward.windows, panes: forward.panes)
        let a = try #require(SessionKillPlan.plan(sessionID: "$2", snapshot: forward,
                                                  attachedSessionID: "$2"))
        let b = try #require(SessionKillPlan.plan(sessionID: "$2", snapshot: reversed,
                                                  attachedSessionID: "$2"))
        #expect(a.switchToBefore == b.switchToBefore)
        #expect(a.switchToBefore == "$0", "name 0 < 1, so it should land on $0")
    }

    /// The dialog should let the user see exactly what will be destroyed, not a generic "Are you sure?".
    @Test("Lists the windows that will be killed and the commands they are running")
    func listsDoomedWindows() throws {
        let plan = try #require(SessionKillPlan.plan(
            sessionID: "$0", snapshot: twoSessions, attachedSessionID: nil))
        #expect(plan.doomed.count == 2)
        #expect(plan.doomed.map(\.name) == ["node", "zsh"])
        #expect(plan.doomed.map(\.command) == ["node", "zsh"])
    }

    /// When no pane can be found, do not fall through to an empty string: the dialog would show a pair of empty guillemets.
    @Test("A window with no pane uses a placeholder command name")
    func windowWithoutPaneGetsPlaceholder() throws {
        let orphan = TmuxSnapshot(
            sessions: [TmuxSessionInfo(sessionID: "$0", name: "s",
                                       attachedClients: 1, activity: 0)],
            windows: [TmuxWindowInfo(sessionID: "$0", windowID: "@0", index: 0,
                                     name: "empty", isActive: true, layout: "")],
            panes: [])
        let plan = try #require(SessionKillPlan.plan(
            sessionID: "$0", snapshot: orphan, attachedSessionID: nil))
        #expect(plan.doomed.first?.command == "foreground process")
    }

    /// Killed externally while the dialog is open: do nothing.
    @Test("If the session no longer exists there is no plan")
    func vanishedSessionHasNoPlan() {
        #expect(SessionKillPlan.plan(sessionID: "$9", snapshot: twoSessions,
                                     attachedSessionID: "$0") == nil)
    }
}
