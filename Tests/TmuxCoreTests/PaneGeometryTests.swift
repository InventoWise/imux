import Testing
@testable import TmuxCore

@Suite("pane geometry")
struct PaneGeometryTests {
    /// A measured 5-pane nested layout (tmux 3.6a, 120x40). A real layout is used rather than a hand-built one,
    /// because it naturally contains the "coincidental alignment" pitfall: the horizontal divider at row 20 is cut by the vertical
    /// divider at column 60 into **two segments** belonging to two unrelated subtrees. A hand-built test would hardly think of constructing this.
    ///
    /// ```
    /// %0 L0  T0  R59 B19      %1 L61 T0  R119 B19
    /// %4 L0  T21 R59 B39      %2 L61 T21 R89  B39
    ///                         %3 L91 T21 R119 B39
    /// ```
    private var nested: WindowGrid {
        WindowGrid(panes: [
            PaneRect(paneID: "%0", left: 0, top: 0, right: 59, bottom: 19),
            PaneRect(paneID: "%4", left: 0, top: 21, right: 59, bottom: 39),
            PaneRect(paneID: "%1", left: 61, top: 0, right: 119, bottom: 19),
            PaneRect(paneID: "%2", left: 61, top: 21, right: 89, bottom: 39),
            PaneRect(paneID: "%3", left: 91, top: 21, right: 119, bottom: 39),
        ])
    }

    /// Two panes split vertically, window width 120.
    private var sideBySide: WindowGrid {
        WindowGrid(panes: [
            PaneRect(paneID: "%0", left: 0, top: 0, right: 59, bottom: 39),
            PaneRect(paneID: "%1", left: 61, top: 0, right: 119, bottom: 39),
        ])
    }

    // MARK: - Size

    /// The window size is derived from the rectangles and not passed separately — `ClientSizeTests` has already shown that tmux's
    /// split is exact (the panes plus 1 divider cell equal the window width exactly), so the derivation is precise.
    /// Passing it separately would add a source of truth that can disagree with the rectangles.
    @Test("Window size is derived from the rectangles")
    func gridSizeDerivedFromRects() {
        #expect(nested.cols == 120)
        #expect(nested.rows == 40)
        #expect(WindowGrid(panes: []).cols == 0)
    }

    @Test("A rectangle's cell count is a closed interval")
    func rectDimensionsAreInclusive() {
        let rect = PaneRect(paneID: "%0", left: 0, top: 0, right: 59, bottom: 19)
        #expect(rect.cols == 60)
        #expect(rect.rows == 20)
    }

    // MARK: - Divider segments

    @Test("Two panes: one vertical divider")
    func simpleVerticalDivider() throws {
        let dividers = sideBySide.dividers()
        try #require(dividers.count == 1, "got \(dividers)")
        let d = dividers[0]
        #expect(d.axis == .column)
        #expect(d.position == 60)
        #expect(d.span == 0...39)
        #expect(d.before == ["%0"])
        #expect(d.after == ["%1"])
    }

    /// A divider is a **segment**, and it breaks at every T-junction — including those that "look like they should be connected".
    ///
    /// At first I expected 4 (column 60 running the full height counting as one). **Measurement rejected that expectation**:
    /// the rectangles cannot recover tmux's tree at all. Construct two layouts
    ///
    /// ```
    /// A  {60x40[…], 59x40[…]}      outer left/right split, each of the two columns split top/bottom
    /// B  [120x20{…}, 120x19{…}]    outer top/bottom split, each of the two rows split left/right
    /// ```
    ///
    /// Their rectangle sets are **identical** (all 0,0,59,19 / 0,21,59,39 / 61,0,119,19 /
    /// 61,21,119,39), but the same `resize-pane -t <top-left> -x 40` has opposite effects:
    /// in A the whole column 60 moves, in B only the upper row moves and the divider of the lower row does not budge.
    ///
    /// So the question "is column 60 one divider or two" **cannot be answered by geometry**.
    /// Fragmented segments are what geometry really knows, and they err on the conservative side: the preview draws only the segment that was grabbed,
    /// better to draw less. The true extent is decided by the new rectangles brought back by `%layout-change` —
    /// and `resize-pane` uses tmux's own tree, so the command itself is correct under both layouts.
    @Test("Nested layout: 6 divider segments, broken at every T-junction")
    func nestedDividersAreSegments() throws {
        let dividers = nested.dividers()
        #expect(dividers.count == 6, "got \(dividers.count): \(dividers)")

        let columns = dividers.filter { $0.axis == .column }
        let rows = dividers.filter { $0.axis == .row }
        try #require(columns.count == 3, "expected 3 vertical segments, got \(columns)")
        try #require(rows.count == 3, "expected 3 horizontal segments, got \(rows)")

        // Column 60 is cut by row 20 into upper and lower segments
        #expect(columns[0].position == 60)
        #expect(columns[0].span == 0...19)
        #expect(columns[0].before == ["%0"])
        #expect(columns[0].after == ["%1"])

        #expect(columns[1].position == 60)
        #expect(columns[1].span == 21...39)
        #expect(columns[1].before == ["%4"])
        #expect(columns[1].after == ["%2"])

        // Column 90: only in the lower part
        #expect(columns[2].position == 90)
        #expect(columns[2].span == 21...39)
        #expect(columns[2].before == ["%2"])
        #expect(columns[2].after == ["%3"])

        // Row 20 is cut by column 60 and column 90 into three segments
        #expect(rows[0].position == 20)
        #expect(rows[0].span == 0...59)
        #expect(rows[0].before == ["%0"])
        #expect(rows[0].after == ["%4"])

        #expect(rows[1].position == 20)
        #expect(rows[1].span == 61...89)
        #expect(rows[1].before == ["%1"])
        #expect(rows[1].after == ["%2"])

        #expect(rows[2].position == 20)
        #expect(rows[2].span == 91...119)
        #expect(rows[2].before == ["%1"])
        #expect(rows[2].after == ["%3"])
    }

    /// The cell at a T-junction belongs to no segment — a divider cell needs panes pressing on it from both sides,
    /// and at the junction the perpendicular side is exactly another divider.
    ///
    /// This is not a defect but a direct consequence of "only claim what can be proven"; hit testing must reach it
    /// with a pixel tolerance (a grab target 1 cell wide is too small anyway, so the tolerance is a necessity, not a patch).
    @Test("A T-junction cell belongs to no divider segment")
    func junctionCellBelongsToNoSegment() {
        #expect(nested.divider(atColumn: 60, row: 20) == nil)
        #expect(nested.divider(atColumn: 90, row: 20) == nil)
        #expect(nested.pane(atColumn: 60, row: 20) == nil, "there is no pane at the junction either")
    }

    @Test("A single pane has no divider")
    func singlePaneHasNoDividers() {
        let grid = WindowGrid(panes: [
            PaneRect(paneID: "%0", left: 0, top: 0, right: 79, bottom: 23),
        ])
        #expect(grid.dividers().isEmpty)
    }

    // MARK: - Hit testing

    @Test("Hit-test a pane by cell coordinates")
    func hitTestFindsPane() {
        #expect(nested.pane(atColumn: 0, row: 0) == "%0")
        #expect(nested.pane(atColumn: 119, row: 39) == "%3")
        #expect(nested.pane(atColumn: 61, row: 21) == "%2")
        // There is no pane on a divider cell
        #expect(nested.pane(atColumn: 60, row: 10) == nil)
        #expect(nested.pane(atColumn: 10, row: 20) == nil)
        // Out of bounds
        #expect(nested.pane(atColumn: 120, row: 0) == nil)
        #expect(nested.pane(atColumn: -1, row: 0) == nil)
    }

    @Test("Hit-test a divider segment by cell coordinates")
    func hitTestFindsDivider() throws {
        let vertical = try #require(nested.divider(atColumn: 60, row: 10))
        #expect(vertical.axis == .column)
        #expect(vertical.position == 60)

        // Row 20, column 10: lands on the horizontal segment of the left half
        let left = try #require(nested.divider(atColumn: 10, row: 20))
        #expect(left.axis == .row)
        #expect(left.span == 0...59)

        // Same row, column 100: lands on the rightmost one, **another** divider segment
        let right = try #require(nested.divider(atColumn: 100, row: 20))
        #expect(right.axis == .row)
        #expect(right.span == 91...119)

        #expect(nested.divider(atColumn: 0, row: 0) == nil, "the inside of a pane is not a divider cell")
    }

    // MARK: - Directional neighbors

    @Test("Directional neighbors", arguments: [
        // Right: cross the divider and find the one with projected overlap. %0 occupies the upper left; to its right are %1 (upper right)
        // and %2 (lower right), and only %1 overlaps it in rows.
        ("%0", PaneDirection.right, "%1" as String?),
        ("%2", .right, "%3"),
        // Down / left / up.
        ("%0", .down, "%4"),
        ("%3", .left, "%2"),
        ("%4", .up, "%0"),
        // At the boundary there is no neighbor.
        ("%0", .left, nil),
        ("%0", .up, nil),
        ("%3", .right, nil),
        ("%3", .down, nil),
        // Tie: %1 has two candidates below (%2 and %3), each overlapping by 29 cells, a complete tie.
        // A tie must have a deterministic resolution — otherwise the same keypress lands on different panes in different runs.
        // Rule: take the left one (for a horizontal tie) / the upper one (for a vertical tie).
        ("%1", .down, "%2"),
        // A nonexistent pane has no neighbor.
        ("%99", .right, nil),
    ])
    func findsNeighbor(pane: String, direction: PaneDirection, expected: String?) {
        #expect(nested.neighbor(of: pane, direction: direction) == expected)
    }
}
