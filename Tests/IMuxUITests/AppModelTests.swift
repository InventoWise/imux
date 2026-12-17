import Foundation
import Testing
@testable import IMuxUI
@testable import TmuxCore

@Suite("AppModel")
@MainActor
struct AppModelTests {
    /// Sessions are numbered in input order: the nth is `$n`. Display order is sorted by name by AppModel itself.
    private func snapshot(sessions: [String],
                          panes: [(pane: String, window: String, active: Bool)] = []) -> TmuxSnapshot {
        TmuxSnapshot(
            sessions: sessions.enumerated().map {
                TmuxSessionInfo(sessionID: "$\($0.offset)", name: $0.element,
                                attachedClients: 0, activity: 0)
            },
            windows: sessions.enumerated().map {
                TmuxWindowInfo(sessionID: "$\($0.offset)", windowID: "@\($0.offset)",
                               index: 0, name: "w", isActive: true, layout: "x")
            },
            panes: panes.map { entry in
                TmuxPaneInfo(sessionID: "$0", windowID: entry.window, paneID: entry.pane,
                             index: 0, isActive: entry.active, width: 80, height: 24,
                             currentPath: "/tmp", currentCommand: "zsh", title: "",
                             cursorX: 0, cursorY: 0, alternateOn: false, wrap: true,
                             cursorVisible: true, insertMode: false,
                             applicationCursorKeys: false, applicationKeypad: false,
                             originMode: false, scrollRegion: 0...23,
                             savedCursorX: nil, savedCursorY: nil,
                             mouseMode: .off, mouseSGR: false,
                             left: 0, top: 0, right: 79, bottom: 23)
            })
    }

    @Test("session list is stably sorted by name")
    func snapshotPopulatesSessionsInStableOrder() {
        let model = AppModel()
        model.apply(snapshot(sessions: ["zeta", "alpha"]))
        #expect(model.sessions.map(\.name) == ["alpha", "zeta"])
    }

    @Test("first snapshot auto-selects the first after sorting")
    func firstSnapshotSelectsFirstSession() {
        let model = AppModel()
        model.apply(snapshot(sessions: ["alpha", "beta"]))
        // The helper numbers in input order: alpha=$0, beta=$1; after sorting alpha is still first.
        #expect(model.selectedSessionID == "$0")
    }

    @Test("an existing selection is not rewritten by later snapshots")
    func existingSelectionSurvivesRefresh() {
        let model = AppModel()
        model.apply(snapshot(sessions: ["alpha", "beta"]))
        model.select(sessionID: "$1")
        model.apply(snapshot(sessions: ["alpha", "beta"]))
        #expect(model.selectedSessionID == "$1")
    }

    /// After the selected session is killed externally we must fall back, otherwise the UI sits on something that no longer exists.
    @Test("falls back to the first after the selected session disappears")
    func selectionFallsBackWhenSessionDisappears() {
        let model = AppModel()
        model.apply(snapshot(sessions: ["alpha", "beta"]))
        model.select(sessionID: "$1")                          // select beta
        model.apply(snapshot(sessions: ["alpha"]))              // beta killed externally
        #expect(model.sessions.count == 1)
        #expect(model.selectedSessionID == "$0",
                "should fall back to the still-existing alpha, not stay on the vanished beta")
    }

    /// The three cases of `activePane(in:)`: take the active-flagged one, else the first,
    /// and an unknown session yields nothing (instead of crashing).
    struct ActivePaneCase: Sendable, CustomTestStringConvertible {
        let testDescription: String
        /// The window is always `@0` (the window of `$0`); only the pane and the active flag differ.
        let panes: [(pane: String, active: Bool)]
        let query: String
        let expected: String?
    }

    @Test("picks the active pane", arguments: [
        ActivePaneCase(testDescription: "active preferred",
                       panes: [("%0", false), ("%1", true)], query: "$0", expected: "%1"),
        ActivePaneCase(testDescription: "first pane when no active flag",
                       panes: [("%7", false), ("%8", false)], query: "$0", expected: "%7"),
        ActivePaneCase(testDescription: "unknown session yields no pane instead of crashing",
                       panes: [("%0", true)], query: "$99", expected: nil),
    ])
    func activePaneResolution(_ c: ActivePaneCase) {
        let model = AppModel()
        model.apply(snapshot(sessions: ["alpha"],
                             panes: c.panes.map { ($0.pane, "@0", $0.active) }))
        #expect(model.activePane(in: c.query)?.paneID == c.expected)
    }

    @Test("idle state, not an error, when there are no sessions")
    func emptyStateIsNotAnError() {
        let model = AppModel()
        model.apply(snapshot(sessions: []))
        #expect(model.sessions.isEmpty)
        #expect(model.selectedSessionID == nil)
        #expect(model.activePane(in: "$0") == nil)
    }
}
