import PortForensics
import Testing
import TmuxCore
@testable import IMuxUI

@Suite("port occupant attribution inference")
struct PortAttributionTests {
    private func pane(_ id: String, pid: Int32, window: String = "@1",
                      session: String = "$0", index: Int = 0) -> TmuxPaneInfo {
        TmuxPaneInfo(sessionID: session, windowID: window, paneID: id, index: index,
                     isActive: true, width: 80, height: 24, currentPath: "/tmp",
                     currentCommand: "zsh", title: "t", cursorX: 0, cursorY: 0,
                     alternateOn: false, wrap: true, cursorVisible: true, insertMode: false,
                     applicationCursorKeys: false, applicationKeypad: false, originMode: false,
                     scrollRegion: 0...23, savedCursorX: nil, savedCursorY: nil,
                     mouseMode: .off, mouseSGR: false,
                     left: 0, top: 0, right: 79, bottom: 23, panePID: pid)
    }

    /// Measured chain: node 9369 ← tsx 56962 ← pnpm 56914 ← -zsh 38802 ← tmux 38801
    private let realChain: [ProcessFacts] = [
        .init(pid: 9369, ppid: 56962, user: "tester", command: "node --require tsx src/index.ts"),
        .init(pid: 56962, ppid: 56914, user: "tester", command: "node tsx/dist/cli.mjs watch"),
        .init(pid: 56914, ppid: 38802, user: "tester", command: "node pnpm dev"),
        .init(pid: 38802, ppid: 38801, user: "tester", command: "-zsh"),
        .init(pid: 38801, ppid: 1, user: "tester", command: "tmux"),
    ]

    @Test("hits pane_pid after four hops")
    func attributesToPane() {
        let result = PortAttributor.attribute(
            chain: realChain,
            panePIDs: [38802: pane("%0", pid: 38802)],
            sessionNames: ["$0": "appdevapi"])
        #expect(result == .pane(sessionID: "$0", sessionName: "appdevapi",
                                windowID: "@1", windowIndex: 0, paneID: "%0"))
    }

    /// The name must not be written as "another tmux server" — the function cannot get the information
    /// "which server we are connected to" (Task 4 I-1 already changed the UI text and the enum docs accordingly, and the test name was missed then).
    /// What really holds is only "there is a tmux on the chain, but under it none of the panes known to my snapshot",
    /// and when the snapshot has not caught up, what is hit may well be **our own** server. A test name is one of the
    /// sentences maintainers read most, and it must not be the only one on this chain still making grand claims.
    @Test("reaches tmux but is not in our known pane_pid set → cannot tell which server")
    func detectsOtherTmuxServer() {
        let result = PortAttributor.attribute(
            chain: realChain, panePIDs: [:], sessionNames: [:])
        #expect(result == .otherTmuxServer)
    }

    @Test("parent chain breaks at launchd (daemonized) → no attribution, no guessing")
    func daemonisedProcessIsUnattributed() {
        let chain: [ProcessFacts] = [
            .init(pid: 700, ppid: 1, user: "tester", command: "/usr/local/bin/myserver"),
        ]
        #expect(PortAttributor.attribute(chain: chain, panePIDs: [38802: pane("%0", pid: 38802)],
                                         sessionNames: [:]) == .unattributed)
    }

    @Test("the pane hit is the **first** one met on the chain, not the last")
    func picksNearestPaneAncestor() {
        let result = PortAttributor.attribute(
            chain: realChain,
            panePIDs: [38802: pane("%0", pid: 38802), 56914: pane("%9", pid: 56914)],
            sessionNames: ["$0": "s"])
        #expect(result == .pane(sessionID: "$0", sessionName: "s",
                                windowID: "@1", windowIndex: 0, paneID: "%9"))
    }
}
