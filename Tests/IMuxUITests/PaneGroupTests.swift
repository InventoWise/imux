import CoreGraphics
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

@Suite("pane group")
@MainActor
struct PaneGroupTests {
    final class RecordingSink: TerminalSink {
        var fed: [UInt8] = []
        var grids: [(cols: Int, rows: Int)] = []
        func feed(_ bytes: [UInt8]) { fed.append(contentsOf: bytes) }
        func resize(cols: Int, rows: Int) { grids.append((cols, rows)) }
        var text: String { String(decoding: fed, as: UTF8.self) }
    }

    private func grid(_ rects: [(String, Int, Int, Int, Int)]) -> WindowGrid {
        WindowGrid(panes: rects.map {
            PaneRect(paneID: $0.0, left: $0.1, top: $0.2, right: $0.3, bottom: $0.4)
        })
    }

    private var single: WindowGrid { grid([("%0", 0, 0, 119, 39)]) }
    private var sideBySide: WindowGrid {
        grid([("%0", 0, 0, 59, 39), ("%1", 61, 0, 119, 39)])
    }
    /// Right column split again top/bottom: %0 | (%1 top / %2 bottom)
    private var threePanes: WindowGrid {
        grid([("%0", 0, 0, 59, 39), ("%1", 61, 0, 119, 19), ("%2", 61, 21, 119, 39)])
    }

    private func makeGroup(reportInterval: Duration = .zero) -> PaneGroupController {
        PaneGroupController(makeController: { PaneController() },
                            reportInterval: reportInterval)
    }

    /// Records the client size the group reports.
    private final class GridLog {
        var reported: [(cols: Int, rows: Int)] = []
        var last: (cols: Int, rows: Int)? { reported.last }
    }

    private func makeGroup(logging log: GridLog,
                           reportInterval: Duration = .zero) -> PaneGroupController {
        let group = makeGroup(reportInterval: reportInterval)
        group.onClientGrid = { cols, rows in log.reported.append((cols, rows)) }
        return group
    }

    // MARK: - Incremental reconciliation

    @Test("first apply: each pane gets one controller")
    func firstApplyCreatesControllers() {
        let group = makeGroup()
        let change = group.apply(sideBySide, activePaneID: "%0")

        #expect(change.added == ["%0", "%1"])
        #expect(change.removed.isEmpty)
        #expect(change.resized.isEmpty)
        #expect(group.paneIDs == ["%0", "%1"])
        #expect(group.controller(for: "%0")?.paneID == "%0", "the controller should already have claimed the pane")
        #expect(group.controller(for: "%1")?.paneID == "%1")
    }

    /// This is the reason the whole incremental reconciliation exists: a pane that stays **must not swap its controller**.
    /// Swapping equals switching episode — RIS + full-screen capture, and the user sees a flash;
    /// and the layout changes on every drag, which would become a whole-window flash per drag.
    @Test("applying the same grid repeatedly: controller instances unchanged, no change")
    func reapplyingSameGridKeepsControllers() {
        let group = makeGroup()
        _ = group.apply(sideBySide, activePaneID: "%0")
        let before = group.controller(for: "%0")

        let change = group.apply(sideBySide, activePaneID: "%0")

        #expect(change.added.isEmpty)
        #expect(change.removed.isEmpty)
        #expect(change.resized.isEmpty)
        #expect(group.controller(for: "%0") === before, "the controller was swapped")
    }

    @Test("adding a pane: only it is added, other instances unchanged")
    func splitAddsOnlyTheNewPane() {
        let group = makeGroup()
        _ = group.apply(sideBySide, activePaneID: "%0")
        let kept = group.controller(for: "%0")
        let shrunk = group.controller(for: "%1")

        let change = group.apply(threePanes, activePaneID: "%2")

        #expect(change.added == ["%2"])
        #expect(change.removed.isEmpty)
        // %1 goes from the whole column to the upper half — the rectangle changed but the controller must stay
        #expect(change.resized == ["%1"])
        #expect(group.controller(for: "%0") === kept)
        #expect(group.controller(for: "%1") === shrunk)
    }

    @Test("pane disappears: removed and its controller retired")
    func killedPaneIsRemovedAndDetached() {
        let group = makeGroup()
        _ = group.apply(threePanes, activePaneID: "%0")
        let doomed = group.controller(for: "%2")

        let change = group.apply(sideBySide, activePaneID: "%0")

        #expect(change.removed == ["%2"])
        #expect(group.controller(for: "%2") == nil)
        #expect(doomed?.paneID == nil, "the retired controller should already be detached, otherwise it would still eat %output")
        // %1 grows from the upper half back to the whole column
        #expect(change.resized == ["%1"])
    }

    /// A pure size change (dragging a divider) must not produce added/removed — otherwise every drag switches episode.
    @Test("only resized is reported when only the size changes")
    func pureResizeReportsOnlyResized() {
        let group = makeGroup()
        _ = group.apply(sideBySide, activePaneID: "%0")

        let dragged = grid([("%0", 0, 0, 39, 39), ("%1", 41, 0, 119, 39)])
        let change = group.apply(dragged, activePaneID: "%0")

        #expect(change.added.isEmpty)
        #expect(change.removed.isEmpty)
        #expect(change.resized == ["%0", "%1"])
    }

    // MARK: - Focus

    @Test("on first apply the focus lands on tmux's active pane")
    func initialFocusFollowsActivePane() {
        let group = makeGroup()
        _ = group.apply(sideBySide, activePaneID: "%1")
        #expect(group.focusedPaneID == "%1")
    }

    /// Focus is **purely local** state (D1): later reconciliation must not pull it back to tmux's active pane,
    /// otherwise when an external client clicks another pane, our focus would run off with it.
    @Test("when focus already exists reconciliation does not follow tmux's active pane")
    func reconcileDoesNotStealLocalFocus() {
        let group = makeGroup()
        _ = group.apply(sideBySide, activePaneID: "%0")
        group.focus("%1")

        _ = group.apply(sideBySide, activePaneID: "%0")

        #expect(group.focusedPaneID == "%1", "the local focus was pulled away by tmux's active pane")
    }

    /// After the focused pane (%2) disappears, fall back first to tmux's active pane; when the active pane is not in the grid either,
    /// fall back to the first one in the grid.
    @Test("fallback when the focused pane disappears", arguments: [
        // fall back to the active pane
        ("%1", "%1"),
        // when the active pane is not there either, fall back to the first one in the grid
        ("%99", "%0"),
    ])
    func focusFallsBackWhenFocusedPaneDisappears(activePaneID: String, expected: String) {
        let group = makeGroup()
        _ = group.apply(threePanes, activePaneID: "%0")
        group.focus("%2")

        _ = group.apply(sideBySide, activePaneID: activePaneID)

        #expect(group.focusedPaneID == expected)
    }

    @Test("move focus by direction")
    func focusMovesByDirection() {
        let group = makeGroup()
        _ = group.apply(threePanes, activePaneID: "%0")

        #expect(group.moveFocus(.right) == "%1")
        #expect(group.focusedPaneID == "%1")
        #expect(group.moveFocus(.down) == "%2")
        #expect(group.moveFocus(.down) == nil, "should not move any further at the bottom")
        #expect(group.focusedPaneID == "%2")
        #expect(group.moveFocus(.left) == "%0")
    }

    @Test("focus cannot land on a pane outside the grid")
    func focusRejectsUnknownPane() {
        let group = makeGroup()
        _ = group.apply(sideBySide, activePaneID: "%0")
        group.focus("%99")
        #expect(group.focusedPaneID == "%0")
    }

    // MARK: - Output routing

    @Test("%output goes only to the corresponding controller")
    func outputRoutesToOwningController() {
        let group = makeGroup()
        _ = group.apply(sideBySide, activePaneID: "%0")
        let sink0 = RecordingSink()
        let sink1 = RecordingSink()
        group.controller(for: "%0")?.bind(sink: sink0)
        group.controller(for: "%1")?.bind(sink: sink1)
        group.controller(for: "%0")?.endRestore()
        group.controller(for: "%1")?.endRestore()

        group.handleOutput(pane: "%0", bytes: Array("left".utf8))
        group.handleOutput(pane: "%1", bytes: Array("right".utf8))
        group.handleOutput(pane: "%99", bytes: Array("stray".utf8))

        #expect(sink0.text == "left")
        #expect(sink1.text == "right")
    }

    // MARK: - Size conversion

    /// The grid is **pinned to the top-left corner**, and all the remaining blank is at the bottom-right.
    ///
    /// It used to be centered, changed after manual acceptance: while dragging the window the container changes every frame, while the grid waits for tmux
    /// to come back before changing, and centering would make the terminal slide as a whole to stay centered — "one step late" stacked with "moving",
    /// is what the user called choppy. At rest the cost is near zero (the remainder is less than one cell).
    ///
    /// This blank is **not the letterbox of §58.2** — that one means "the size is decided by another client",
    /// and comes with a status bar hint; here it is merely not dividing evenly, which is the norm and should not be hinted.
    @Test("the grid is pinned to the top-left corner, the remainder is blank at the bottom-right")
    func gridIsAnchoredTopLeading() throws {
        let group = makeGroup()
        group.noteCellSize(CGSize(width: 10, height: 20))
        _ = group.apply(sideBySide, activePaneID: "%0")

        // grid 120x40 → 1200x800 pixels; container 1300x900 → 50 left on each side
        let container = CGSize(width: 1300, height: 900)
        let left = try #require(group.frame(for: "%0", containerSize: container))
        let right = try #require(group.frame(for: "%1", containerSize: container))

        #expect(left.origin.x == 0)
        #expect(left.origin.y == 0)
        #expect(left.width == 600, "60 cells × 10")
        #expect(left.height == 800)

        // The divider cell (column 60) falls between the two, exactly 10 pixels:
        // left pane's right edge 50+600=650, right pane's left edge 660.
        // Written as a single literal rather than `50 + 610` — the `#expect` macro infers the type of each side
        // of a binary expression independently, and `50 + 610` in that context becomes `Int`, never equal when compared with CGFloat
        // (measured: `(660.0) == (660)` reports failure).
        #expect(right.origin.x == 610, "61 cells × 10")
        #expect(left.maxX == 600)
        #expect(right.width == 590, "59 cells × 10")
    }

    /// On the first frame no SwiftTerm has reported bounds yet, so the cell size cannot be computed. At this moment it **must not**
    /// return nil: the view does not render → SwiftTerm does not land → bounds are never reported → deadlock.
    /// Lay out by the cell-count proportion first, and the next frame is exact.
    @Test("without a cell size fall back to proportion rather than not drawing")
    func frameFallsBackToProportionalLayout() throws {
        let group = makeGroup()
        _ = group.apply(sideBySide, activePaneID: "%0")

        let container = CGSize(width: 1200, height: 400)
        let left = try #require(group.frame(for: "%0", containerSize: container))
        let right = try #require(group.frame(for: "%1", containerSize: container))

        // grid 120 columns: %0 takes 0…59 (60 cells), %1 starts from cell 61
        #expect(left.origin.x == 0)
        #expect(left.width == 600, "60/120 × 1200")
        #expect(right.origin.x == 610, "61/120 × 1200")
        #expect(left.height == 400, "40 rows fill 400")
    }

    @Test("a nonexistent pane has no pixel frame")
    func frameOfUnknownPaneIsNil() {
        let group = makeGroup()
        _ = group.apply(sideBySide, activePaneID: "%0")
        #expect(group.frame(for: "%99", containerSize: CGSize(width: 800, height: 600)) == nil)
    }

    // MARK: - Client size reporting

    // The group is the only outlet for size (§50): the pane level sends no size command.

    @Test("the pixel container size is reported after conversion by the cell size")
    func containerSizeConvertsThroughCellSize() async {
        let log = GridLog()
        let group = makeGroup(logging: log)

        group.noteContainerSize(CGSize(width: 800, height: 600))
        await Task.yield()
        #expect(log.reported.isEmpty, "must not report blindly while the cell size is unknown")

        group.noteCellSize(CGSize(width: 8, height: 16))
        await Task.yield()
        #expect(log.last?.cols == 100, "800 / 8")
        #expect(log.last?.rows == 37, "600 / 16 rounded down")
    }

    /// The cell size **arriving later** is the norm: on the first frame no SwiftTerm has reported bounds.
    /// That container size must not be dropped then, otherwise the first screen stays at tmux's original size forever.
    @Test("when the cell size arrives later the earlier container size is computed after the fact")
    func lateCellSizeReplaysContainerSize() async {
        let log = GridLog()
        let group = makeGroup(logging: log)
        group.noteContainerSize(CGSize(width: 1600, height: 900))
        group.noteCellSize(CGSize(width: 10, height: 20))
        await Task.yield()
        #expect(log.last?.cols == 160)
        #expect(log.last?.rows == 45)
    }

    /// **Throttle, not debounce** (changed after manual acceptance, see `scheduleReport`).
    /// The contract has three clauses, and missing one ruins the feel:
    /// 1. The first one is sent **immediately** — when dragging the window the terminal follows on the spot, not jumping after the hand stops;
    /// 2. Later changes within the window do not each send one — otherwise one `refresh-client -C` per frame;
    /// 3. The last one is always sent — otherwise the size would stop at some frame mid-drag.
    @Test("continuous reporting: leading edge sent immediately + trailing fills in the last one")
    func rapidReportsAreThrottled() async throws {
        let log = GridLog()
        let group = makeGroup(logging: log, reportInterval: .milliseconds(50))

        for cols in [100, 90, 80, 70] { group.reportClientGrid(cols: cols, rows: 24) }

        // The first one must **already** be sent — this is the watershed against debounce,
        // it cannot be waited for by polling: if it can be waited for, a debounce implementation would pass too.
        #expect(log.reported.first?.cols == 100, "the leading edge was not sent immediately, got \(log.reported)")

        // The trailing arrival uses polling.
        for _ in 0..<100 where log.reported.count < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        // "No third one" is an absence assertion, so only an observation window can be given.
        try await Task.sleep(for: .milliseconds(150))

        #expect(log.reported.count == 2, "there should be only two, leading + trailing, got \(log.reported)")
        #expect(log.last?.cols == 70, "the trailing one did not carry the last value")
    }

    /// **Criterion flipped by measurement in v0.3** (this used to assert "report not a single cell when shared").
    ///
    /// Basis of the flip: `window-size` defaults (also the value measured on the user's machine) to `latest`
    /// — the most recently used client decides, and every normal tmux client reports its own size.
    /// The old rule duplicated tmux's own arbitration and was far more conservative, with the result that any session with "a terminal still open elsewhere"
    /// never fit (measured: 6 of the user's 7 sessions).
    @Test("size is still reported on a shared session, left to window-size arbitration")
    func sharedSessionStillReports() async {
        let log = GridLog()
        let group = makeGroup(logging: log)
        group.setSharedWithOtherClients(true)

        group.reportClientGrid(cols: 140, rows: 42)
        await Task.yield()

        #expect(log.last?.cols == 140, "a shared session should also report its size like a normal client")
        #expect(log.last?.rows == 42)
    }

    // MARK: - letterbox（§58.2）

    struct LetterboxCase: Sendable, CustomTestStringConvertible {
        let shared: Bool
        /// The wanted size we report to tmux; nil = never reported. The server grid is fixed at 120x40 (sideBySide).
        let requested: (cols: Int, rows: Int)?
        let letterboxed: Bool
        let label: String
        var testDescription: String { label }
    }

    @Test("letterbox criterion: shared and the server grid is smaller than wanted", arguments: [
        // No letterbox when exclusive — even if the pixels do not divide evenly and leave a margin. The blank is the norm,
        // and this flag would make the status bar say "size decided by other clients", which would be a lie.
        LetterboxCase(shared: false, requested: (200, 60), letterboxed: false, label: "exclusive"),
        // Counts as letterbox only when shared and the server grid is smaller (we want larger)
        LetterboxCase(shared: true, requested: (200, 60), letterboxed: true, label: "shared · server smaller"),
        // Shared but the server grid is not smaller (what we want is smaller): no letterbox
        LetterboxCase(shared: true, requested: (100, 30), letterboxed: false, label: "shared · server not smaller"),
        // With no wanted size ever reported there is nothing to judge: with no baseline do not fabricate a conclusion
        LetterboxCase(shared: true, requested: nil, letterboxed: false, label: "shared · never reported a size"),
    ])
    func letterbox(_ c: LetterboxCase) {
        let group = makeGroup()
        _ = group.apply(sideBySide, activePaneID: "%0")   // server grid 120x40
        if c.shared { group.setSharedWithOtherClients(true) }
        if let requested = c.requested {
            group.reportClientGrid(cols: requested.cols, rows: requested.rows)
        }
        #expect(group.isLetterboxed == c.letterboxed)
    }

    // MARK: - Grid alignment

    /// When a pane that stays changes size, the terminal grid must follow tmux's rectangle.
    /// The view's pixel frame only decides how much room it takes; if the grid is off by one cell, every later incremental byte is drawn in the wrong column.
    @Test("a pane whose size changes aligns the terminal grid to the tmux rectangle")
    func resizedPanesGetServerGridApplied() {
        let group = makeGroup()
        _ = group.apply(sideBySide, activePaneID: "%0")
        let sink = RecordingSink()
        group.controller(for: "%0")?.bind(sink: sink)
        sink.grids.removeAll()

        let dragged = grid([("%0", 0, 0, 39, 39), ("%1", 41, 0, 119, 39)])
        _ = group.apply(dragged, activePaneID: "%0")

        #expect(sink.grids.last?.cols == 40, "got \(sink.grids)")
        #expect(sink.grids.last?.rows == 40)
    }

    // MARK: - Dragging dividers

    @Test("divider segments update with the layout, and are cached")
    func dividersFollowLayout() {
        let group = makeGroup()
        #expect(group.dividers.isEmpty)

        _ = group.apply(sideBySide, activePaneID: "%0")
        #expect(group.dividers.count == 1)
        #expect(group.dividers.first?.axis == .column)

        // Right column split again top/bottom: column 60 is cut into two segments by row 20, plus the segment at row 20.
        _ = group.apply(threePanes, activePaneID: "%0")
        #expect(group.dividers.count == 3, "got \(group.dividers.map(\.id))")

        group.teardown()
        #expect(group.dividers.isEmpty, "the handles should not still be there after the group is torn down")
    }

    /// The grab area is wider than the real 1 cell — 1 cell is too small for a mouse, and the T-shaped crossing belongs to
    /// no segment, so without widening a small patch near the crossing could not be grabbed.
    @Test("a divider segment's grab area rides on its own cell, widened to be grabbable")
    func dividerFrameStraddlesItsCell() throws {
        let group = makeGroup()
        group.noteCellSize(CGSize(width: 10, height: 20))
        _ = group.apply(sideBySide, activePaneID: "%0")
        let divider = try #require(group.dividers.first)

        let container = CGSize(width: 1300, height: 900)
        let box = try #require(group.frame(forDivider: divider, containerSize: container))
        let left = try #require(group.frame(for: "%0", containerSize: container))

        // pinned to the top-left: the center of column 60 is 60.5×10 = 605
        #expect(box.midX == 605)
        #expect(box.width == 10, "use the cell width when the cell is larger than the minimum grab width")
        #expect(box.minX == left.maxX, "the divider should join exactly at the left pane's right edge")
        #expect(box.minY == 0)
        #expect(box.height == 800, "spans the full height, 40 rows × 20")
    }

    @Test("widened to be grabbable when the cell is narrower than the minimum grab width")
    func narrowCellsGetWidenedGrabArea() throws {
        let group = makeGroup()
        group.noteCellSize(CGSize(width: 3, height: 4))
        _ = group.apply(sideBySide, activePaneID: "%0")
        let divider = try #require(group.dividers.first)
        let box = try #require(group.frame(forDivider: divider,
                                           containerSize: CGSize(width: 900, height: 900)))
        #expect(box.width == 6, "a 3pt cell cannot be grabbed, should be widened to 6")
    }

    @Test("pixel displacement quantized to whole cells")
    func pixelsQuantizeToCells() {
        let group = makeGroup()
        #expect(group.quantize(100, axis: .column) == 0, "do not guess while the cell size is unknown")

        group.noteCellSize(CGSize(width: 10, height: 20))
        #expect(group.quantize(30, axis: .column) == 3)
        #expect(group.quantize(-30, axis: .column) == -3)
        #expect(group.quantize(4, axis: .column) == 0, "less than half a cell does not move")
        #expect(group.quantize(6, axis: .column) == 1, "past half snaps to the next cell")
        #expect(group.quantize(30, axis: .row) == 2, "in the row direction counted as one cell per 20pt")
    }

    @Test("drag lands: the anchor pane's new cell count")
    func resizeCommandComputesAnchorSize() throws {
        let group = makeGroup()
        group.noteCellSize(CGSize(width: 10, height: 20))
        _ = group.apply(sideBySide, activePaneID: "%0")
        let divider = try #require(group.dividers.first)

        let command = try #require(group.resizeCommand(for: divider, pixelDelta: 30))
        #expect(command.paneID == "%0", "the anchor should be the pane on the front side of the divider segment")
        #expect(command.axis == .column)
        #expect(command.size == 63, "%0 was originally 60 cells, dragged 3 cells right")

        let back = try #require(group.resizeCommand(for: divider, pixelDelta: -200))
        #expect(back.size == 40, "dragged 20 cells left")
    }

    /// Better not to send than to send a command that tmux will **silently clamp**: measured, out of bounds is not an error,
    /// the neighbor is squeezed to 1 column, and what the user sees is the layout suddenly collapsing.
    @Test("no command is sent when it does not move a full cell or would squeeze a pane out")
    func resizeCommandRefusesDegenerateDrags() throws {
        let group = makeGroup()
        group.noteCellSize(CGSize(width: 10, height: 20))
        _ = group.apply(sideBySide, activePaneID: "%0")
        let divider = try #require(group.dividers.first)

        #expect(group.resizeCommand(for: divider, pixelDelta: 3) == nil, "less than half a cell")
        #expect(group.resizeCommand(for: divider, pixelDelta: 0) == nil)
        #expect(group.resizeCommand(for: divider, pixelDelta: -700) == nil,
                "%0 has only 60 cells, 70 cells to the left would squeeze it negative")
    }

    /// A horizontal divider segment drags the height.
    @Test("a horizontal divider segment is computed in the row direction")
    func horizontalDividerResizesRows() throws {
        let group = makeGroup()
        group.noteCellSize(CGSize(width: 10, height: 20))
        _ = group.apply(threePanes, activePaneID: "%0")
        let row = try #require(group.dividers.first { $0.axis == .row })

        let command = try #require(group.resizeCommand(for: row, pixelDelta: 40))
        #expect(command.paneID == "%1", "the upper side of row 20 is %1")
        #expect(command.axis == .row)
        #expect(command.size == 22, "%1 was originally 20 rows (0…19), dragged down 2 rows")
    }

    // MARK: - Teardown

    @Test("teardown retires all controllers")
    func teardownDetachesEverything() {
        let group = makeGroup()
        _ = group.apply(threePanes, activePaneID: "%0")
        let controllers = group.paneIDs.compactMap { group.controller(for: $0) }
        #expect(controllers.count == 3)

        group.teardown()

        #expect(group.paneIDs.isEmpty)
        #expect(group.focusedPaneID == nil)
        for controller in controllers {
            #expect(controller.paneID == nil, "the controller still claims the pane after teardown")
        }
    }
}
