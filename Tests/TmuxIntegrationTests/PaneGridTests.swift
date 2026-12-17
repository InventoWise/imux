import Foundation
import Testing
@testable import TmuxCore

/// The half of the geometry that goes through real tmux: the format string gained 4 fields, and **parsing must really succeed**.
///
/// Unit tests feed hand-written lines, which can't prove this: if something like `pane_left` doesn't exist in some version,
/// tmux expands it to an empty string → `f.count` is still 35 (`TmuxPaneInfo.formatFields.count`,
/// the guard only requires ≥ 33) but the values are 0 → a pile of degenerate
/// (0,0,0,0) rectangles, the layout is all drawn in one cell at the top left, and **nothing reports an error**.
/// So the assertions here must land on "the rectangles are distinct from each other and fit together", not just assert "parsing didn't return nil".
@Suite("pane grid on real tmux", .serialized)
struct PaneGridTests {
    @Test("Three-pane layout: rectangles parse correctly and fit exactly")
    func realSplitWindowProducesTiledGrid() async throws {
        let harness = try TmuxHarness()
        try harness.makeSession(cols: 120, rows: 40)
        defer { harness.kill() }
        // // Left column 60 wide, the right column split top and bottom — the same nested layout as used by the geometry unit tests.
        try harness.cli(["split-window", "-h", "-t", harness.sessionName])
        try harness.cli(["split-window", "-v", "-t", "%1"])

        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmuxPath, socketName: harness.socketName,
            sessionName: harness.sessionName, rows: 40, cols: 120))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let snapshot = try await TmuxSnapshot.fetch(using: client)
        let window = try #require(snapshot.windows.first)
        let grid = snapshot.grid(inWindow: window.windowID)

        try #require(grid.panes.count == 3, "expected 3 panes, got \(grid.panes)")
        #expect(grid.cols == 120, "grid width got \(grid.cols)")
        #expect(grid.rows == 40, "grid height got \(grid.rows)")

        // // Criteria for degenerate rectangles: the three rectangles must be distinct from each other, and none is (0,0,0,0).
        // // Asserting only "parsing succeeded" can't catch the failure of "the field doesn't exist and was expanded to an empty string".
        #expect(Set(grid.panes.map { "\($0.left),\($0.top),\($0.right),\($0.bottom)" }).count == 3,
                "the rectangles of the three panes have duplicates, most likely the fields weren't parsed out: \(grid.panes)")
        for rect in grid.panes {
            #expect(rect.cols > 1 && rect.rows > 1,
                    "degenerate rectangle \(rect) — `pane_left/top/right/bottom` may not exist in this version")
        }

        // // They fit together: every cell belongs either to some pane or to some divider segment, and can't be no-man's-land.
        // // The only exception is a T-shaped junction (where two divider segments meet, with no pane pressing on either side).
        let dividers = grid.dividers()
        var orphans: [(Int, Int)] = []
        for column in 0..<grid.cols {
            for row in 0..<grid.rows where grid.pane(atColumn: column, row: row) == nil {
                let onDivider = dividers.contains { divider in
                    switch divider.axis {
                    case .column: divider.position == column && divider.span.contains(row)
                    case .row: divider.position == row && divider.span.contains(column)
                    }
                }
                if !onDivider { orphans.append((column, row)) }
            }
        }
        // // This layout has just one T-shaped junction: the cell where the right column's horizontal divider meets the vertical divider.
        #expect(orphans.count <= 1,
                "there are \(orphans.count) cells that belong to neither a pane nor a divider segment: \(orphans.prefix(10))")

        // // There really is a pane on each side of the vertical divider
        let columnDividers = dividers.filter { $0.axis == .column }
        try #require(!columnDividers.isEmpty, "no vertical divider segment found: \(dividers)")
        for divider in columnDividers {
            #expect(!divider.before.isEmpty && !divider.after.isEmpty,
                    "one side of a divider segment is empty: \(divider)")
        }
    }
}
