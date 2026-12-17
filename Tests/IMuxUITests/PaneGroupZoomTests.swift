import CoreGraphics
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

@Suite("pane group: zoom")
@MainActor
struct PaneGroupZoomTests {
    private func grid(_ rects: [(String, Int, Int, Int, Int)]) -> WindowGrid {
        WindowGrid(panes: rects.map {
            PaneRect(paneID: $0.0, left: $0.1, top: $0.2, right: $0.3, bottom: $0.4)
        })
    }

    /// Measured on tmux 3.6a, a 100x30 left/right split: `6b8b,100x30,0,0{50x30,0,0,0,49x30,51,0,1}`.
    private var sideBySide: WindowGrid { grid([("%0", 0, 0, 49, 29), ("%1", 51, 0, 99, 29)]) }

    private func makeGroup() -> PaneGroupController {
        PaneGroupController(makeController: { PaneController() }, reportInterval: .zero)
    }

    private let container = CGSize(width: 1000, height: 300)

    @Test("zoom: the zoomed one fills the whole window, the other is covered, dividers collapse, focus lands on it")
    func zoomShowsOnlyZoomedPane() {
        let group = makeGroup()
        group.apply(sideBySide, activePaneID: "%1")
        group.apply(sideBySide, activePaneID: "%1", zoomedPaneID: "%0")
        #expect(group.zoomedPaneID == "%0")
        #expect(group.isHidden("%1"))
        #expect(!group.isHidden("%0"))
        #expect(group.dividers.isEmpty)
        #expect(group.focusedPaneID == "%0")
        // No cellSize yet: laid out by cell-count proportion, 100 columns × 30 rows → each cell 10×10.
        #expect(group.frame(for: "%0", containerSize: container)
                == CGRect(x: 0, y: 0, width: 1000, height: 300))
    }

    /// The order measured in a full `swift test` (2026-10-15): the snapshot establishes the zoom first → arrow key `moveFocus`
    /// to the neighbor (then `leaveZoom`) → the `*Z` event of the original `resize-pane -Z` arrives late, repeating the same
    /// zoom target. It must not pull the focus back to the zoomed pane.
    @Test("repeating the same zoom target while zoomed (a late *Z): does not overwrite the locally moved focus")
    func repeatedZoomKeepsLocalFocus() {
        let group = makeGroup()
        group.apply(sideBySide, activePaneID: "%1")
        group.apply(sideBySide, activePaneID: "%1", zoomedPaneID: "%1")
        #expect(group.focusedPaneID == "%1")
        #expect(group.moveFocus(.left) == "%0")
        group.apply(sideBySide, activePaneID: "%0", zoomedPaneID: "%1")
        #expect(group.focusedPaneID == "%0")
    }

    @Test("zoom and restore only change the size of the zoomed pane; the covered controller is not swapped")
    func zoomTogglesResizeOnlyZoomedPane() {
        let group = makeGroup()
        group.apply(sideBySide, activePaneID: "%0")
        let hidden = group.controller(for: "%1")

        let zoom = group.apply(sideBySide, activePaneID: "%0", zoomedPaneID: "%0")
        #expect(zoom.added.isEmpty && zoom.removed.isEmpty)
        #expect(zoom.resized == ["%0"])

        let unzoom = group.apply(sideBySide, activePaneID: "%0")
        #expect(unzoom.resized == ["%0"])
        #expect(group.zoomedPaneID == nil)
        #expect(!group.dividers.isEmpty)
        #expect(group.controller(for: "%1") === hidden, "restore must not rebuild the covered pane")
    }

    @Test("zoom target not in the grid: treated as not zoomed")
    func unknownZoomTargetIsIgnored() {
        let group = makeGroup()
        group.apply(sideBySide, activePaneID: "%0", zoomedPaneID: "%9")
        #expect(group.zoomedPaneID == nil)
        #expect(!group.isHidden("%1"))
    }

    @Test("moving focus by direction while zoomed: neighbors are found from the layout before zooming")
    func moveFocusWhileZoomedUsesFullLayout() {
        let group = makeGroup()
        group.apply(sideBySide, activePaneID: "%0", zoomedPaneID: "%0")
        #expect(group.moveFocus(.right) == "%1")
    }

    @Test("teardown clears the zoom state")
    func teardownClearsZoom() {
        let group = makeGroup()
        group.apply(sideBySide, activePaneID: "%0", zoomedPaneID: "%0")
        group.teardown()
        #expect(group.zoomedPaneID == nil)
    }

    @Test("recognize the zoomed pane from %layout-change (string taken from a real capture, tmux 3.6a)")
    func zoomedPaneFromLayoutChange() {
        #expect(TmuxLayout.zoomedPane(flags: "*Z", visibleLayout: "a87d,100x30,0,0,0") == "%0")
        #expect(TmuxLayout.zoomedPane(
            flags: "*", visibleLayout: "6b8b,100x30,0,0{50x30,0,0,0,49x30,51,0,1}") == nil)
        #expect(TmuxLayout.zoomedPane(flags: "*Z", visibleLayout: "garbage") == nil)
    }
}
