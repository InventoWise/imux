import Foundation
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// The "location" segment in the port conflict banner (the banner spec of View 4 in the design draft: `appdevapi · 0:node`).
///
/// This segment is the **most useful** part of the banner: when a port is taken, the first thing you want to know is **who** took it.
/// The earlier banner jumped from the title straight to the raw error text, missing this segment entirely.
@MainActor
struct PaneLocationTests {
    private func snapshot() -> TmuxSnapshot {
        TmuxSnapshot(
            sessions: [TmuxSessionInfo(sessionID: "$0", name: "appdevapi",
                                       attachedClients: 1, activity: 0)],
            windows: [TmuxWindowInfo(sessionID: "$0", windowID: "@0", index: 0,
                                     name: "node", isActive: true, layout: ""),
                      TmuxWindowInfo(sessionID: "$0", windowID: "@1", index: 1,
                                     name: "zsh", isActive: false, layout: "")],
            panes: [pane("%0", "@0", "node"), pane("%1", "@1", "zsh")])
    }

    private func pane(_ id: String, _ window: String, _ command: String) -> TmuxPaneInfo {
        TmuxPaneInfo(sessionID: "$0", windowID: window, paneID: id,
                     index: 0, isActive: true, width: 80, height: 24,
                     currentPath: "/tmp", currentCommand: command, title: "",
                     cursorX: 0, cursorY: 0, alternateOn: false, wrap: true,
                     cursorVisible: true, insertMode: false,
                     applicationCursorKeys: false, applicationKeypad: false,
                     originMode: false, scrollRegion: 0...23,
                     savedCursorX: nil, savedCursorY: nil,
                     mouseMode: .off, mouseSGR: false,
                     left: 0, top: 0, right: 79, bottom: 23)
    }

    @Test("session name · window index:window name")
    func formatsSessionAndWindow() {
        #expect(PaneLocation.describe(pane: "%0", in: snapshot()) == "appdevapi · 0:node")
        #expect(PaneLocation.describe(pane: "%1", in: snapshot()) == "appdevapi · 1:zsh")
    }

    /// The pane may be gone while the banner is still up (process exited, window killed).
    /// Then **show no location** rather than make one up — the rest of the banner (port, raw error text)
    /// still holds, and one segment that cannot be looked up should not tear down the whole notice.
    @Test("the pane is gone: no location, no making one up")
    func returnsNilForVanishedPane() {
        #expect(PaneLocation.describe(pane: "%99", in: snapshot()) == nil)
    }

    @Test("no snapshot: no location")
    func returnsNilWithoutSnapshot() {
        #expect(PaneLocation.describe(pane: "%0", in: nil) == nil)
    }
}
