import Foundation
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// The order "restore event first, stale snapshot later" while zoomed (final review A).
///
/// `PaneZoomTests.moveFocusLeavesZoom` occasionally went red under the load of a full `swift test`:
/// the snapshot taken before `select-pane` (`isZoomed=1`, active=%1) was applied by `syncGroup` later than `%layout-change` (no Z),
/// and `apply` forces the focus onto the zoomed pane while zoomed,
/// writing back the focus the user had just moved to the neighbor. No real tmux here, that order is constructed directly.
@Suite("zoom: a stale snapshot must not override a newer layout event")
@MainActor
struct PaneZoomStaleSnapshotTests {
    private static let layout = "0000,80x24,0,0{40x24,0,0,0,39x24,41,0,1}"

    private func pane(_ id: String, left: Int, right: Int, active: Bool) -> TmuxPaneInfo {
        TmuxPaneInfo(sessionID: "$0", windowID: "@0", paneID: id, index: id == "%0" ? 0 : 1,
                     isActive: active, width: 40, height: 24, currentPath: "/tmp",
                     currentCommand: "zsh", title: "", cursorX: 0, cursorY: 0, alternateOn: false,
                     wrap: true, cursorVisible: true, insertMode: false,
                     applicationCursorKeys: false, applicationKeypad: false, originMode: false,
                     scrollRegion: 0...23, savedCursorX: nil, savedCursorY: nil, mouseMode: .off,
                     mouseSGR: false, left: left, top: 0, right: right, bottom: 23, panePID: 0)
    }

    private func snapshot(zoomed: Bool, active: String, sequence: UInt64) -> TmuxSnapshot {
        // Rectangles of list-panes overlap while zoomed (measured on tmux 3.6a): the zoomed %1 fills the whole window, %0 keeps its pre-zoom rectangle;
        // `window_layout` is still the full pre-zoom layout.
        let zoomedRects = zoomed && active == "%1"
        let p1 = zoomedRects ? pane("%1", left: 0, right: 79, active: true)
                             : pane("%1", left: 41, right: 79, active: active == "%1")
        return TmuxSnapshot(
            sessions: [TmuxSessionInfo(sessionID: "$0", name: "s", attachedClients: 0, activity: 0)],
            windows: [TmuxWindowInfo(sessionID: "$0", windowID: "@0", index: 0, name: "w",
                                     isActive: true, layout: Self.layout, isZoomed: zoomed)],
            panes: [pane("%0", left: 0, right: 39, active: active == "%0"), p1],
            sequence: sequence)
    }

    @Test("a stale snapshot (isZoomed=1) arriving after the restore event does not pull the focus back to the zoomed pane")
    func staleZoomedSnapshotAfterRestoreEvent() {
        let session = IMuxSession()
        session.visibleEpisodeWindowID = "@0"
        // The snapshot that zooms %1 (sequence 1, far earlier than the arrival time of the events below).
        session.model.apply(snapshot(zoomed: true, active: "%1", sequence: 1))
        session.syncGroup(windowID: "@0")
        let group = session.paneGroup
        #expect(group.zoomedPaneID == "%1")

        // The user presses an arrow key while zoomed: the local focus moves to %0 first, then the restore event arrives.
        #expect(group.moveFocus(.left) == "%0")
        session.applyLayout(window: "@0", layout: Self.layout, zoomedPaneID: nil)
        #expect(group.zoomedPaneID == nil)

        // The stale snapshot (taken before select-pane, sequence 1) is only applied now.
        session.syncGroup(windowID: "@0")
        #expect(group.zoomedPaneID == nil, "the event already said restore, the old snapshot cannot write the zoom back")
        #expect(group.focusedPaneID == "%0")
        // The grid source looks at the snapshot's own zoom flag: still the full pre-zoom layout (no overlap), not the overlapping list-panes rectangles.
        let full = TmuxLayout.parse(Self.layout)
        #expect(group.grid.panes == full?.panes)
    }

    @Test("a snapshot whose fetch began after the event is still authoritative: an external re-zoom is followed by the snapshot")
    func newerSnapshotStillWins() {
        let session = IMuxSession()
        session.visibleEpisodeWindowID = "@0"
        session.model.apply(snapshot(zoomed: false, active: "%0", sequence: 1))
        session.syncGroup(windowID: "@0")
        session.applyLayout(window: "@0", layout: Self.layout, zoomedPaneID: nil)

        session.model.apply(snapshot(zoomed: true, active: "%1", sequence: .max))
        session.syncGroup(windowID: "@0")
        #expect(session.paneGroup.zoomedPaneID == "%1")
    }
}
