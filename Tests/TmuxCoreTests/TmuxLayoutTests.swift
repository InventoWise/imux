import Testing
@testable import TmuxCore

/// Layout string parsing. All fixtures are **captured by measurement** (§28: the parser must be fixture-driven),
/// not hand-built from the grammar — a hand-built fixture can only prove the parser agrees with my understanding of the grammar.
@Suite("Layout string parsing")
struct TmuxLayoutTests {
    @Test("Single pane")
    func singlePane() throws {
        let grid = try #require(TmuxLayout.parse("b25d,80x24,0,0,0"))
        #expect(grid.panes.count == 1)
        #expect(grid.panes[0] == PaneRect(paneID: "%0", left: 0, top: 0, right: 79, bottom: 23))
        #expect(grid.cols == 80)
        #expect(grid.rows == 24)
    }

    /// A measured string: one pane in the left column, the right column split top/bottom again.
    @Test("Nested: {} is a left/right split, [] is a top/bottom split")
    func nestedLayout() throws {
        let grid = try #require(TmuxLayout.parse(
            "d67e,80x24,0,0{40x24,0,0,0,39x24,41,0[39x12,41,0,1,39x11,41,13,2]}"))
        #expect(grid.panes == [
            PaneRect(paneID: "%0", left: 0, top: 0, right: 39, bottom: 23),
            PaneRect(paneID: "%1", left: 41, top: 0, right: 79, bottom: 11),
            PaneRect(paneID: "%2", left: 41, top: 13, right: 79, bottom: 23),
        ])
        #expect(grid.cols == 80)
        #expect(grid.rows == 24)
        // It must be the same geometry as what `pane_left/top/right/bottom` read out —
        // if the two paths give different results, the picture would jump between "event-driven" and "snapshot-driven".
        #expect(grid.dividers().count == 3)
    }

    /// **This is the place in the whole parser that is easiest to get wrong**: the number at the end of a leaf is the pane **id**,
    /// not the pane index. Measured construction (split four times, then kill the middle one):
    /// the index is `0,1,2,3` while the leaves read `0,4,3,2`, corresponding to `%0 %4 %3 %2`.
    /// Resolving by index would shift the whole layout after any kill-pane, and report no error.
    @Test("The number at the end of a leaf is the pane id, not the index")
    func leafCarriesPaneIDNotIndex() throws {
        let grid = try #require(TmuxLayout.parse(
            "4218,80x24,0,0{40x24,0,0[40x12,0,0{20x12,0,0,0,19x12,21,0,4},40x11,0,13,3]," +
            "39x24,41,0,2}"))
        #expect(grid.panes.map(\.paneID) == ["%0", "%4", "%3", "%2"])
        #expect(grid.rect("%4") == PaneRect(paneID: "%4", left: 21, top: 0, right: 39, bottom: 11))
        #expect(grid.rect("%2") == PaneRect(paneID: "%2", left: 41, top: 0, right: 79, bottom: 23))
        #expect(grid.rect("%3") == PaneRect(paneID: "%3", left: 0, top: 13, right: 39, bottom: 23))
    }

    /// Better to reject the whole thing than parse partially: half a layout means drawing too few or too many panes,
    /// and a missing pane reports no error — the user would just see a blank area.
    @Test("A malformed string is rejected as a whole", arguments: [
        "",                                   // empty
        "b25d",                               // checksum only
        "b25d,",                              // nothing after the checksum
        "b25d,80x24,0,0",                     // neither a container nor a leaf
        "b25d,80x24,0,0{}",                   // empty container
        "b25d,80x24,0,0{40x24,0,0,0",         // bracket not closed
        "b25d,80x24,0,0,0}",                  // extra closing bracket
        "b25d,0x24,0,0,0",                    // zero width
        "b25d,80x0,0,0,0",                    // zero height
        "b25d,80x24,0,0,0,extra",             // trailing junk
        "not-a-layout",                       // not a layout at all
    ])
    func rejectsMalformed(layout: String) {
        #expect(TmuxLayout.parse(layout) == nil, "should have been rejected: [\(layout)]")
    }

    /// The parsed rectangles must fit together exactly — the only invariant that absolute positioning of rectangles relies on.
    @Test("The parse result fits together")
    func parsedRectsTile() throws {
        let grid = try #require(TmuxLayout.parse(
            "4218,120x40,0,0{60x40,0,0[60x20,0,0,0,60x19,0,21,4],59x40,61,0,2}"))
        #expect(grid.cols == 120)
        #expect(grid.rows == 40)
        // Two blocks in the left column plus one divider row in between exactly equal the window height
        let top = try #require(grid.rect("%0"))
        let bottom = try #require(grid.rect("%4"))
        #expect(bottom.top == top.bottom + 2, "there should be exactly 1 divider cell between top and bottom")
        // Two columns left and right plus one divider column exactly equal the window width
        let right = try #require(grid.rect("%2"))
        #expect(right.left == top.right + 2, "there should be exactly 1 divider cell between left and right")
    }
}
