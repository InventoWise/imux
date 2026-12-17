import CoreGraphics
import Foundation
import Observation
import TmuxCore

/// What happened to the pane set and the geometry in one reconcile.
///
/// They are reported in three kinds because **the costs differ by three orders of magnitude**: `added` goes through a whole round of
/// close stream → subscribe → capture rebuild (RIS + thousands of lines), `removed` unsubscribes,
/// while `resized` only changes a rectangle. Lumping them into one "changed" would make every frame of
/// dragging a divider pay for a rebuild.
public struct PaneGroupChange: Equatable, Sendable {
    public let added: [String]
    public let removed: [String]
    /// Panes that stayed in the group but whose rectangle changed.
    public let resized: [String]

    public var isEmpty: Bool { added.isEmpty && removed.isEmpty && resized.isEmpty }
}

/// One window's set of panes: each pane has its own `PaneController`,
/// and geometry is whatever tmux's rectangles say (design doc §50).
///
/// Phase 2's episode = one pane; splits generalize it to episode = **one window**.
/// The key to the generalization is not "how many controllers are held" but that **a pane that stays never changes controller**:
/// changing controller = changing episode = RIS + full-screen capture, and layout changes on every drag.
/// So `apply` is an incremental reconcile, not a rebuild.
///
/// **Only the pane set decides episode identity, geometry does not take part**: this is not a style choice.
/// The "does not self-excite" argument in `IMuxSession.reconcileEpisode` explicitly depends on "geometry not being in the criterion":
/// every drop of a divider drag sends `resize-pane`, which brings `%layout-change` and a new snapshot,
/// and once the criterion takes geometry in, the argument's premise vanishes on the spot. Geometry changes only update `grid`.
@MainActor
@Observable
public final class PaneGroupController {
    /// The layout tmux reported. The single source of truth: we never compute splits ourselves.
    public private(set) var grid = WindowGrid(panes: [])

    /// All divider segments of the current layout.
    ///
    /// **Cached rather than computed each time**: the complexity of `WindowGrid.dividers()` is
    /// `candidate positions × cells along the line × pane count`, and the view body traverses it every frame to place the drag
    /// handles. The layout changes only in `apply`, so computing once is enough.
    public private(set) var dividers: [PaneDivider] = []

    /// The pane that holds GUI focus. **Purely local state** (§58.1 D1): looking is not selecting,
    /// and tmux's active pane is only pulled over lazily before input.
    public private(set) var focusedPaneID: String?

    /// The zoomed pane (tmux `resize-pane -Z`). `nil` = nothing zoomed.
    ///
    /// **The state lives in tmux; this is just a mirror**: the only write entry is `apply`, sourced from the flags of `%layout-change`
    /// or the snapshot's `window_zoomed_flag`. When zoomed, `grid` is still the full layout from before the zoom
    /// (measured on tmux 3.6a: `window_layout` does not change in the zoomed state); the zoomed one is laid out at full window size and the others
    /// are covered; controllers and terminal views are kept: tmux still pushes their `%output` (measured),
    /// so no new capture is needed on restore.
    public private(set) var zoomedPaneID: String?

    /// Panes covered while zoomed (not drawn, no clicks, but not torn down).
    public func isHidden(_ paneID: String) -> Bool {
        guard let zoomedPaneID else { return false }
        return paneID != zoomedPaneID
    }

    /// A pane's real rectangle in tmux right now: the zoomed one fills the whole window (its pty is also resized by tmux to
    /// the whole window size), and the others are as in the layout (for covered panes tmux does not change their size:
    /// measured in the zoomed state, `list-panes` still shows %1 as 49x30).
    static func effectiveRect(_ paneID: String, in grid: WindowGrid,
                              zoomed: String?) -> PaneRect? {
        guard let rect = grid.rect(paneID) else { return nil }
        guard paneID == zoomed else { return rect }
        return PaneRect(paneID: paneID, left: 0, top: 0,
                        right: grid.cols - 1, bottom: grid.rows - 1)
    }

    /// Pixel size of a single character cell, derived from the view (SwiftTerm's `cellDimension` is internal).
    /// Until it is available no pixel frame can be computed, and callers fall back to the degraded layout accordingly.
    public private(set) var cellSize: CGSize?

    /// Whether this session is still connected by other clients.
    ///
    /// **It no longer suppresses size reports** (v0.3 changed per measurement, §58). The original rule was "if others are connected,
    /// change not a single cell", but measurement showed that rule duplicates tmux's own arbitration and is far more conservative:
    /// `window-size` defaults to `latest` (also the value measured on the user's machine): **the most recently used
    /// client decides**, and every normal tmux client reports its own size. iMux refused to report,
    /// so any session "still open in a terminal elsewhere" never fit, and almost all of the user's
    /// sessions are like that (measured: 6 of 7 had attached≥1).
    ///
    /// Now it has just one use: explaining **why the terminal is not filled**. See `isLetterboxed`.
    public private(set) var isSharedWithOtherClients = false

    /// The container cell count we most recently wanted, also the comparison baseline for `isLetterboxed`.
    ///
    /// (The old comment said "while shared, only record and do not send; send again once exclusive again": that described the v0.3
    /// suppression that was deleted and has long been untrue. Now it is always sent.)
    public private(set) var requestedGrid: (cols: Int, rows: Int)?

    /// Outlet for the client size, wired by `IMuxSession` into a single `refresh-client -C`.
    /// **This is the only outlet**: the pane level sends no size commands (see the comments in `PaneController`).
    @ObservationIgnored public var onClientGrid: ((Int, Int) -> Void)?

    /// paneID → controller. Not observed: views re-evaluate on `grid` changes and then look this table up;
    /// observing the table itself would only trigger two rounds on the same change.
    @ObservationIgnored private var controllersByID: [String: PaneController] = [:]
    @ObservationIgnored private let makeController: () -> PaneController
    /// The container's most recently reported pixel size. Kept because the cell size may arrive **later**:
    /// on the first frame no SwiftTerm view has reported bounds, so the cell count cannot be computed, and that container
    /// size can only be stored until `noteCellSize` arrives to compute it afterward.
    @ObservationIgnored private var containerSize: CGSize?
    @ObservationIgnored private var reportTask: Task<Void, Never>?
    @ObservationIgnored private let reportInterval: Duration
    /// The moment of the last real send. The leading-edge criterion for throttling.
    @ObservationIgnored private var lastReportAt: ContinuousClock.Instant?

    /// - Parameters:
    ///   - makeController: builds the controller for a new pane. In production `IMuxSession` injects it
    ///     (it must wire the command outlet and the lazy-focus hook).
    ///   - reportInterval: the **throttle** window for client-size reports (not a pure debounce,
    ///     for the reason see `scheduleReport`). Tests pass `.zero` to avoid waiting.
    public init(makeController: @escaping () -> PaneController = { PaneController() },
                reportInterval: Duration = .milliseconds(33)) {
        self.makeController = makeController
        self.reportInterval = reportInterval
    }

    /// Grid order (tmux's pane index order).
    public var paneIDs: [String] { grid.panes.map(\.paneID) }

    public func controller(for paneID: String) -> PaneController? { controllersByID[paneID] }

    public var focusedController: PaneController? {
        focusedPaneID.flatMap { controllersByID[$0] }
    }

    // MARK: - Reconcile

    /// Apply tmux's new grid, returning this round's delta.
    ///
    /// - Parameter activePaneID: the window's active pane as tmux sees it. **Used only as a fallback
    ///   when focus is lost**, not to sync focus: external clients can change the active pane at any time,
    ///   and following it would make local focus jump for no reason.
    ///   **Exception when the zoom target changes** (nil→X or X→Y): focus is forced onto the zoomed pane.
    ///   Repeating the same target while zoomed leaves focus alone, see the comment in the method body.
    /// - Parameter newGrid: always the **full layout from before the zoom**.
    /// - Parameter zoomedPaneID: the zoomed pane tmux reported; `nil` = nothing zoomed.
    @discardableResult
    public func apply(_ newGrid: WindowGrid, activePaneID: String?,
                      zoomedPaneID requestedZoom: String? = nil) -> PaneGroupChange {
        let previousGrid = grid
        let previousZoom = zoomedPaneID
        // A zoom target not in the grid counts as not zoomed: there is a race between snapshot and event, and covering too little beats covering everything.
        let newZoom = requestedZoom.flatMap { newGrid.rect($0) != nil ? $0 : nil }
        let previous = Dictionary(previousGrid.panes.map { ($0.paneID, $0) }) { first, _ in first }
        let current = Dictionary(newGrid.panes.map { ($0.paneID, $0) }) { first, _ in first }

        var added: [String] = []
        var resized: [String] = []
        for rect in newGrid.panes {
            guard previous[rect.paneID] != nil else { added.append(rect.paneID); continue }
            // What is compared is the **real rectangle**: on zoom / restore the layout string does not change, only the zoomed pane's size does.
            if Self.effectiveRect(rect.paneID, in: previousGrid, zoomed: previousZoom)
                != Self.effectiveRect(rect.paneID, in: newGrid, zoomed: newZoom) {
                resized.append(rect.paneID)
            }
        }
        let removed = previousGrid.panes.map(\.paneID).filter { current[$0] == nil }

        grid = newGrid
        zoomedPaneID = newZoom
        // While zoomed only one pane is on screen, so there is no divider to drag.
        dividers = newZoom == nil ? newGrid.dividers() : []

        for paneID in removed {
            // Detach before dropping the reference: a retired controller still carries a debounce task,
            // and if it were merely removed from the table it would keep running and keep consuming `%output`.
            controllersByID.removeValue(forKey: paneID)?.detach()
        }
        for paneID in added {
            let controller = makeController()
            // Closing the stream comes before everything (§15.4): until the sink is bound and the capture rebuild completes,
            // any increment entering the renderer would put the starting point off, and the whole screen would be misaligned.
            controller.beginRestore()
            controller.adopt(paneID: paneID)
            controllersByID[paneID] = controller
        }

        if let newZoom, newZoom != previousZoom {
            // At the moment zoom starts (or the zoom target changes), only it is left on screen, and the keyboard can only land on it
            // (tmux's window_zoom also makes it active first).
            // **Force only when the target changes**: afterward focus is local (design §58). When a late `*Z` event or
            // a snapshot repeats the same zoom target, it must not undo the user's moveFocus. The full `swift test`
            // measured this ordering (2026-10-15): the snapshot first establishes the zoom → arrow-key moveFocus to a neighbor and
            // leaveZoom → the original `resize-pane -Z`'s `*Z` event arrives late and pulls focus back to the zoomed
            // pane, and after restore focus sits on the wrong one.
            focusedPaneID = newZoom
        } else if focusedPaneID.map({ current[$0] == nil }) ?? true {
            focusedPaneID = activePaneID.flatMap { current[$0] != nil ? $0 : nil }
                ?? newGrid.panes.first?.paneID
        }

        // A pane whose size changed must immediately align the terminal grid to tmux's rectangle.
        // Newly added panes are not handled here: their grid is set by `PaneStateRestorer.restore`
        // at rebuild time from `pane_width/height`, and the sink is mostly not bound yet at this point.
        for paneID in resized {
            guard let rect = Self.effectiveRect(paneID, in: newGrid, zoomed: newZoom) else { continue }
            controllersByID[paneID]?.applyServerGrid(cols: rect.cols, rows: rect.rows)
        }
        return PaneGroupChange(added: added, removed: removed, resized: resized)
    }

    /// The whole group retires (switching window / disconnect).
    public func teardown() {
        reportTask?.cancel()
        reportTask = nil
        for controller in controllersByID.values { controller.detach() }
        controllersByID.removeAll()
        grid = WindowGrid(panes: [])
        dividers = []
        focusedPaneID = nil
        zoomedPaneID = nil
        containerSize = nil
        requestedGrid = nil
    }

    // MARK: - Dragging dividers (§58.3)

    /// The grab area of one divider segment.
    ///
    /// Wider than its real 1 cell: 1 cell (about 8pt) is too small for a mouse, and at T-shaped
    /// intersections the junction **belongs to no segment** (geometrically a divider cell needs a pane pressing on both sides),
    /// so without widening there would be a small spot near the junction that cannot be grabbed. The widening is symmetric, half to each side.
    ///
    /// The cost, stated plainly: the widened part **covers the terminal**, and a click within those few pixels is eaten by the handle,
    /// so a text selection cannot be dragged across a pane edge. So do not raise `minimumThickness`:
    /// it is the trade-off point between feel and "do not block the terminal", and bigger is not better.
    public func frame(forDivider divider: PaneDivider, containerSize: CGSize,
                      minimumThickness: CGFloat = 6) -> CGRect? {
        guard let cellSize, !grid.panes.isEmpty else { return nil }
        // The coordinate origin must match `frame(for:containerSize:)` (both pin the top-left),
        // otherwise the handle would be offset from the real gap, by an amount that depends on the remainder, which looks like "cannot grab it accurately".
        // `containerSize` is unused now but kept in the signature: the call sites sit right next to the pane layout,
        // and two methods taking the same parameters keeps the next person from thinking they anchor to different things.
        _ = containerSize
        let length = CGFloat(divider.span.count)

        switch divider.axis {
        case .column:
            let thickness = Swift.max(cellSize.width, minimumThickness)
            let center = (CGFloat(divider.position) + 0.5) * cellSize.width
            return CGRect(x: center - thickness / 2,
                          y: CGFloat(divider.span.lowerBound) * cellSize.height,
                          width: thickness, height: length * cellSize.height)
        case .row:
            let thickness = Swift.max(cellSize.height, minimumThickness)
            let center = (CGFloat(divider.position) + 0.5) * cellSize.height
            return CGRect(x: CGFloat(divider.span.lowerBound) * cellSize.width,
                          y: center - thickness / 2,
                          width: length * cellSize.width, height: thickness)
        }
    }

    /// Pixel displacement → whole-cell delta. **Quantized snapping** (§58.3): the preview during dragging goes through this too,
    /// so the line jumps cell by cell and the drop position necessarily matches the preview.
    public func quantize(_ pixels: CGFloat, axis: PaneDividerAxis) -> Int {
        guard let cellSize else { return 0 }
        let cell = axis == .column ? cellSize.width : cellSize.height
        guard cell > 0 else { return 0 }
        return Int((pixels / cell).rounded())
    }

    /// The command to send when a drag lands.
    ///
    /// - Returns: `nil` = this drag should send nothing (moved less than one cell, the anchor pane is gone,
    ///   or it would squeeze it to 0 cells). **Not sending** beats sending a command that tmux silently clamps:
    ///   measured, going out of bounds reports no error and the neighbor is squeezed to 1 column, so the user sees the layout suddenly collapse.
    public func resizeCommand(for divider: PaneDivider,
                              pixelDelta: CGFloat) -> (paneID: String,
                                                       axis: PaneDividerAxis,
                                                       size: Int)? {
        guard let anchor = divider.anchor, let rect = grid.rect(anchor) else { return nil }
        let cells = quantize(pixelDelta, axis: divider.axis)
        guard cells != 0 else { return nil }
        // The anchor pane's **leading edge** does not move in this drag (the opposite edge moves),
        // so the new cell count is the old cell count plus the displacement.
        let size = (divider.axis == .column ? rect.cols : rect.rows) + cells
        guard size >= 1 else { return nil }
        return (anchor, divider.axis, size)
    }

    // MARK: - Focus

    /// A pane outside the grid is ignored outright: with focus pointing at a nonexistent pane,
    /// every later input would fall into the void, with no error at all.
    public func focus(_ paneID: String) {
        guard grid.rect(paneID) != nil else { return }
        focusedPaneID = paneID
    }

    /// Move focus in a direction.
    /// - Returns: the pane moved to; `nil` = hit the edge in that direction, focus stays.
    @discardableResult
    public func moveFocus(_ direction: PaneDirection) -> String? {
        guard let current = focusedPaneID,
              let next = grid.neighbor(of: current, direction: direction) else { return nil }
        focusedPaneID = next
        return next
    }

    // MARK: - Output routing

    /// The event stream carries output for all of this session's panes, and only this group's get in.
    /// `PaneController.handleOutput` checks the paneID again itself: the two criteria are not redundant:
    /// this one blocks "not this group's", that one blocks "the controller has already retired".
    public func handleOutput(pane: String, bytes: [UInt8]) {
        controllersByID[pane]?.handleOutput(pane: pane, bytes: bytes)
    }

    // MARK: - Size conversion

    public func noteCellSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let changed = cellSize != size
        cellSize = size
        // The cell size arriving **later** is the norm: on the first frame no SwiftTerm view has reported bounds,
        // so that container size cannot be converted to a cell count and can only be stored. Compute it here, otherwise the first screen forever
        // stays at tmux's original size (Phase 1 hit the same kind of pit: layout earlier than adopt).
        if changed, let containerSize { noteContainerSize(containerSize) }
    }

    /// The container's (terminal area's) pixel size changed. Convert to a cell count and report it to tmux.
    ///
    /// This is the **only** entry that drives the window size. `ClientSizeTests` measured that
    /// `refresh-client -C` alone suffices: a single pane goes from 80x24 to 100x30,
    /// and after splits it likewise drives the whole window, with tmux splitting it itself, seamlessly.
    public func noteContainerSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        containerSize = size
        guard let target = clientGrid(for: size) else { return }
        reportClientGrid(cols: target.cols, rows: target.rows)
    }

    /// The **window-level** size facts that must be carried wholesale to the new group on an episode change.
    ///
    /// Made into a snapshot instead of copying them one by one at call sites: the original copied `cellSize` and
    /// `requestedGrid`, and missed `containerSize`, which was the root cause of the
    /// cold-start regression hit in manual acceptance (see the comment on `adopt` below). A hand-copied field list is bound to drift,
    /// so let the type do the counting.
    public struct SizeFacts {
        let cellSize: CGSize?
        let containerSize: CGSize?
        let requestedGrid: (cols: Int, rows: Int)?
    }

    /// Take the snapshot **before** switching groups: `teardown()` clears all three.
    public var sizeFacts: SizeFacts {
        SizeFacts(cellSize: cellSize, containerSize: containerSize, requestedGrid: requestedGrid)
    }

    /// Carry over the previous group's size facts.
    ///
    /// `containerSize` must be carried too. It is the **raw input**, and `requestedGrid` is only the derivation from it
    /// and `cellSize`; in the GUI's real order the container pixels arrive first and the cell size later,
    /// so at the moment of switching groups the derivation often does not exist yet. A new group that missed carrying the raw input finds
    /// **nothing to recompute** when the cell size arrives (`noteCellSize`'s recompute requires `containerSize` non-nil),
    /// so not one `refresh-client -C` can be sent, and the terminal stays at tmux's old
    /// size, while `GeometryReader`'s `.onChange(initial: true)` fires only once in its lifetime,
    /// and the second chance waits until the user drags the window by hand. Measured symptom: for 12 seconds after launch the control
    /// client stayed at the 80 columns from connection time.
    ///
    /// The first two are assigned directly without going through `noteCellSize`/`noteContainerSize`: **carrying over is not
    /// "the size changed"**, and should not send commands as a side effect. The one that should be sent is supplied explicitly via `requestedGrid`.
    public func adopt(_ facts: SizeFacts) {
        cellSize = facts.cellSize
        containerSize = facts.containerSize
        if let grid = facts.requestedGrid {
            reportClientGrid(cols: grid.cols, rows: grid.rows)
        }
    }

    /// Report the cell count directly. Use this when the view layer already has the cell count (or in tests simulating "the view is this big").
    public func reportClientGrid(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        requestedGrid = (cols, rows)
        scheduleReport()
    }

    /// Whether this session is still connected by others. **Affects only the wording of `isLetterboxed`**,
    /// and no longer suppresses reports (reason see that property).
    public func setSharedWithOtherClients(_ shared: Bool) {
        isSharedWithOtherClients = shared
    }

    /// We reported a size but the server did not give it to us, and this session really is still connected by others.
    /// The floating hint (`StatusPillView`) explains "why the terminal is not filled" from it (§58.2).
    ///
    /// Reporting is no longer suppressed, so this holds only when **arbitration did not let us win**:
    /// `window-size` configured as `smallest` / `manual`, or the other side just became latest.
    ///
    /// The pin has been removed: the on-screen window's size is arbitrated by `window-size latest`, and the most recently active
    /// client decides. When other clients attach at the same time, letterbox is the norm, not an edge case.
    /// When exclusive, the `isSharedWithOtherClients` half of the criterion is kept too: when exclusive the server
    /// will sooner or later give us the size we asked for, and the short gap is just round-trip latency, so hinting at it would be noise.
    ///
    /// **Do not** confuse it with "the margin left when pixels do not divide evenly":
    /// that is the norm (cells are integers), and hinting at it would leave a false sentence up forever.
    public var isLetterboxed: Bool {
        guard isSharedWithOtherClients, let requestedGrid, !grid.panes.isEmpty else { return false }
        return grid.cols < requestedGrid.cols || grid.rows < requestedGrid.rows
    }

    /// **Throttle, not debounce.** This distinction was forced by manual acceptance.
    ///
    /// It used to be a pure trailing debounce: every size change canceled the previous `Task.sleep` and rescheduled.
    /// But when macOS live-resizes a window it emits size events continuously, so **not one command
    /// could be sent during the entire drag**, until the hand paused for a whole window and it jumped once, abruptly. The user's own words were
    /// "it follows, but in jerks".
    ///
    /// Changed to leading-edge immediate send + one send per window + a trailing send for the last value:
    /// - the first displacement is reported on the spot, so the drag looks alive;
    /// - later changes within the window only update the target value, adding no commands;
    /// - the trailing one on release guarantees the final size is right and does not stop at some mid-way frame.
    ///
    /// 33ms ≈ 30Hz. It used to be 50ms, based on "a round trip already takes 35ms", but the biggest part of
    /// that 35ms (the reconcile debounce + three lists) was removed by `applyLayout`'s
    /// event fast path: geometry is now taken straight from `%layout-change`, and the round trip is just
    /// the command itself (p99 1.4ms). The report rate then directly sets the refresh rate, so 30Hz is possible.
    ///
    /// Do not raise it further either: every `refresh-client -C` makes tmux relay out the window and send
    /// every process a SIGWINCH, and things like vim / htop redraw the whole screen. 30Hz already follows the hand well enough.
    private func scheduleReport() {
        guard requestedGrid != nil else { return }
        let now = ContinuousClock.now
        if let last = lastReportAt, now - last < reportInterval {
            // Still inside the throttle window: only schedule the trailing one, and fetch the value when it fires (it is necessarily the latest).
            reportTask?.cancel()
            let wait = reportInterval - (now - last)
            reportTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled else { return }
                self?.emitReport()
            }
            return
        }
        emitReport()
    }

    private func emitReport() {
        guard let requestedGrid else { return }
        reportTask?.cancel()
        reportTask = nil
        lastReportAt = .now
        onClientGrid?(requestedGrid.cols, requestedGrid.rows)
    }

    /// How large a grid the container can hold: this is the client size to report to tmux.
    ///
    /// **Only the group level reports size**: pane views do not report their own frame (§50). The other way round,
    /// the cell count SwiftTerm computes from the frame would fight back and forth with the rectangle tmux gives whenever they differ by one cell.
    /// Rounded down, with the remainder left blank.
    public func clientGrid(for container: CGSize) -> (cols: Int, rows: Int)? {
        guard let cellSize, cellSize.width > 0, cellSize.height > 0 else { return nil }
        let cols = Int(container.width / cellSize.width)
        let rows = Int(container.height / cellSize.height)
        guard cols > 0, rows > 0 else { return nil }
        return (cols, rows)
    }

    /// The pixel frame a pane occupies in container coordinates. The whole grid is centered, the remainder is margin.
    ///
    /// This margin is **not** §58.2's letterbox: that one means "the window size belongs to another client and we can
    /// only follow", and needs a floating hint; this is only that cells are integers and the container pixels
    /// do not divide evenly, which is the norm, and hinting at it would leave a false sentence up forever.
    ///
    /// The pixel frame only decides how much room the view takes; **the terminal grid is driven explicitly by tmux's
    /// `pane_width/height`** (`TerminalViewSink.resize`), so an error of a few pixels here does not
    /// become "one column too few drawn".
    public func frame(for paneID: String, containerSize: CGSize) -> CGRect? {
        guard let rect = Self.effectiveRect(paneID, in: grid, zoomed: zoomedPaneID) else { return nil }
        guard let cellSize else {
            // No cell size yet, which is inevitable on the first frame: not one SwiftTerm view has reported
            // bounds, and bounds are the only source for deriving the cell size. Lay out first by the **share** of cell counts,
            // not exact, but once the views land they report bounds and the next frame switches to the exact whole-cell layout.
            //
            // The degradation lives here rather than in the view: writing `if has cellSize / else` in the view would make
            // SwiftUI see two different subtrees, and at the moment of switching the terminal would be torn down and rebuilt,
            // losing the content together with the "rebuild claimed" flag, so the new view would stay empty forever.
            let cellWidth = containerSize.width / CGFloat(Swift.max(1, grid.cols))
            let cellHeight = containerSize.height / CGFloat(Swift.max(1, grid.rows))
            return CGRect(x: CGFloat(rect.left) * cellWidth,
                          y: CGFloat(rect.top) * cellHeight,
                          width: CGFloat(rect.cols) * cellWidth,
                          height: CGFloat(rect.rows) * cellHeight)
        }
        // **Pin the top-left corner, do not center.** Centering looks better at rest (the remainder split to both sides),
        // but while dragging the window it is a visible defect: the container changes every frame, and the grid changes only after tmux responds,
        // so the terminal would **slide** as a whole to stay centered: "one step late" stacked on "in motion"
        // is the jerkiness reported in manual acceptance. After pinning the top-left only the blank at the bottom right grows,
        // the content itself does not move, and it matches every terminal app's behavior.
        //
        // The cost at rest is near zero: the grid is computed from the container and reported to tmux, so the remainder is necessarily
        // under one cell (≤ a few pixels). A real letterbox (the server grid clearly smaller,
        // decided by another client) also just puts all the blank at the bottom right, and §58.2 does not require centering.
        //
        // Width and height are **rounded up to whole points**: SwiftTerm lays out cells as `floor(frame ÷ cell)`, and SwiftUI snaps the
        // frame to pixels. When the cell is not an integer (common after a font change), `cols × cell` gets snapped down a little,
        // and it lays out as `cols - 1` columns. Rounding up adds under 1pt, not enough room for one more cell.
        return CGRect(x: CGFloat(rect.left) * cellSize.width,
                      y: CGFloat(rect.top) * cellSize.height,
                      width: (CGFloat(rect.cols) * cellSize.width).rounded(.up),
                      height: (CGFloat(rect.rows) * cellSize.height).rounded(.up))
    }
}
