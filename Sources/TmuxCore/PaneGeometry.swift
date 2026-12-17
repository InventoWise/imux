import Foundation

/// The rectangle a pane occupies in the window grid, in cells, **closed intervals**.
///
/// The four edges come straight from tmux's `#{pane_left/top/right/bottom}` — `#{window_layout}` is not
/// parsed. The layout string is tmux's serialization format (with a checksum and
/// nested brackets), while the rectangle is tmux's own accessor; rectangles are enough for everything Phase 3 needs (render positioning,
/// divider hit testing, directional neighbors), whereas a parser would carry an extra set of fixtures and format conventions.
/// What design doc §50 means by "don't build our own tree" is that geometry belongs to tmux — rectangles are closer to that than parsing strings.
public struct PaneRect: Sendable, Equatable, Identifiable {
    public let paneID: String
    public let left: Int
    public let top: Int
    public let right: Int
    public let bottom: Int

    public var id: String { paneID }

    public init(paneID: String, left: Int, top: Int, right: Int, bottom: Int) {
        self.paneID = paneID
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    public var cols: Int { right - left + 1 }
    public var rows: Int { bottom - top + 1 }

    /// Both ranges are clamped with `max`. tmux never produces a rectangle with right < left, but these numbers
    /// went through string parsing once (`Int(...) ?? 0` in `TmuxPaneInfo.parse`), and once the format
    /// shifts they could produce inverted edges. A `ClosedRange` with inverted bounds is a **runtime crash**,
    /// and this path runs on the GUI main thread — degrading to a 1-cell-wide rectangle (drawn wrong) is far better than
    /// the whole app crashing. The same trade-off as the scrollRegion handling in `TmuxPaneInfo.parse`.
    public var columns: ClosedRange<Int> { left...Swift.max(left, right) }
    public var rowRange: ClosedRange<Int> { top...Swift.max(top, bottom) }

    public func contains(column: Int, row: Int) -> Bool {
        columns.contains(column) && rowRange.contains(row)
    }
}

/// The orientation of a divider: `.column` occupies one column (separating left and right), `.row` occupies one row (separating top and bottom).
///
/// It is not called vertical/horizontal because those two words are always ambiguous between "the direction the divider itself runs" and "the direction it splits",
/// and iTerm2's "Split Vertically", which means a left/right split, is a victim of exactly this ambiguity.
/// Saying "does it occupy a column or a row" has no second reading.
public enum PaneDividerAxis: Sendable, Equatable {
    case column
    case row
}

public enum PaneDirection: Sendable, Equatable {
    case left, right, up, down
}

/// One **segment** of a divider — broken at every T-junction.
///
/// Why not merge into whole lines: **rectangles cannot recover tmux's tree**. Measured on two layouts
///
/// ```
/// A  {60x40[…], 59x40[…]}      outer left/right split, each of the two columns split top/bottom
/// B  [120x20{…}, 120x19{…}]    outer top/bottom split, each of the two rows split left/right
/// ```
///
/// The rectangle sets are identical, but the same `resize-pane -t <top-left> -x 40` has opposite effects:
/// in A the whole column 60 moves, in B only the upper row moves. So the question "is this column one divider or
/// two" **cannot be answered** from geometry, and merging would be guessing.
///
/// Fragmentation is the conservative side: the preview draws only the segment that was grabbed, better to draw too little than too much (drawing too much is
/// lying about a pane that will not move). The true extent is decided by the new rectangles brought back by `%layout-change`,
/// and `resize-pane` goes through tmux's own tree — **the command is correct under both layouts**;
/// the missing tree only affects the length of the preview, not the result.
public struct PaneDivider: Sendable, Equatable, Identifiable {
    public let axis: PaneDividerAxis
    /// The column index for `.column`, the row index for `.row`.
    public let position: Int
    /// The contiguous interval along the divider's direction: for `.column` a row interval, for `.row` a column interval.
    public let span: ClosedRange<Int>
    /// Panes immediately on the leading side (left / top), ordered along the line.
    public let before: [String]
    /// Panes immediately on the trailing side (right / bottom), ordered along the line.
    public let after: [String]

    /// Position + orientation uniquely determine a divider segment (several segments at the same position are told apart by span).
    /// Use it as the SwiftUI `ForEach` identity: when the layout changes, the drag handle is replaced with a new one,
    /// so the previous drag state is never attached to a divider that no longer exists.
    public var id: String {
        "\(axis == .column ? "c" : "r")\(position):\(span.lowerBound)-\(span.upperBound)"
    }

    /// Which pane is the anchor while dragging.
    ///
    /// Picking the first one on the leading side is enough — measured: `resize-pane -t <either one> -x N` moves the
    /// **layout cell** that pane belongs to, and siblings sharing its edge move together (in a 5-pane layout %0 and
    /// %4 share the right boundary, and sending the command to %0 moves both). So we do not need to know that tree.
    public var anchor: String? { before.first }
}

/// The pane grid of a window.
public struct WindowGrid: Sendable, Equatable {
    public let panes: [PaneRect]

    public init(panes: [PaneRect]) {
        self.panes = panes
    }

    /// The window size is derived from the rectangles, **not passed separately**.
    ///
    /// `ClientSizeTests` measured that tmux's split is exact (the widths of the panes plus 1 cell per divider
    /// equal the window width exactly), so the derivation is precise. Passing it separately costs an extra source of truth that can
    /// disagree with the rectangles — and when they disagree the picture shows gaps or overlaps, with nothing reporting an error.
    public var cols: Int { (panes.map(\.right).max() ?? -1) + 1 }
    public var rows: Int { (panes.map(\.bottom).max() ?? -1) + 1 }

    public func rect(_ paneID: String) -> PaneRect? {
        panes.first { $0.paneID == paneID }
    }

    public func pane(atColumn column: Int, row: Int) -> String? {
        panes.first { $0.contains(column: column, row: row) }?.paneID
    }

    /// All divider segments.
    ///
    /// The complexity is `candidate positions × cells along the line × pane count`; at realistic scale (≤100 panes,
    /// ≤200 rows) it is negligible, but it **must not be called every frame** — the caller caches per layout change.
    public func dividers() -> [PaneDivider] {
        segments(axis: .column, extent: rows,
                 nearEdge: { $0.right }, farEdge: { $0.left },
                 span: { $0.rowRange }, sortKey: { $0.top })
            + segments(axis: .row, extent: cols,
                       nearEdge: { $0.bottom }, farEdge: { $0.top },
                       span: { $0.columns }, sortKey: { $0.left })
    }

    public func divider(atColumn column: Int, row: Int) -> PaneDivider? {
        dividers().first { divider in
            switch divider.axis {
            case .column: divider.position == column && divider.span.contains(row)
            case .row: divider.position == row && divider.span.contains(column)
            }
        }
    }

    /// The neighbor across a divider in a given direction.
    ///
    /// The neighbor's first edge is always this pane's last edge + 2 — the 1 cell in between is the divider, measured to hold in
    /// both 2-pane and 5-pane nested layouts. With several candidates take the one with the **largest projected overlap**;
    /// on a complete tie (measured to be reachable: the two candidates below `%1` each overlap by 29 cells) take the upper/left one,
    /// otherwise the same keypress would land on different panes in different runs.
    public func neighbor(of paneID: String, direction: PaneDirection) -> String? {
        guard let focus = rect(paneID) else { return nil }
        switch direction {
        case .right:
            return best(panes.filter { $0.left == focus.right + 2 },
                        overlapping: focus.rowRange, span: { $0.rowRange })
        case .left:
            return best(panes.filter { $0.right == focus.left - 2 },
                        overlapping: focus.rowRange, span: { $0.rowRange })
        case .down:
            return best(panes.filter { $0.top == focus.bottom + 2 },
                        overlapping: focus.columns, span: { $0.columns })
        case .up:
            return best(panes.filter { $0.bottom == focus.top - 2 },
                        overlapping: focus.columns, span: { $0.columns })
        }
    }

    // MARK: - Internals

    private func best(_ candidates: [PaneRect], overlapping target: ClosedRange<Int>,
                      span: (PaneRect) -> ClosedRange<Int>) -> String? {
        candidates
            .compactMap { rect -> (rect: PaneRect, overlap: Int, start: Int)? in
                let range = span(rect)
                let lower = Swift.max(range.lowerBound, target.lowerBound)
                let upper = Swift.min(range.upperBound, target.upperBound)
                guard upper >= lower else { return nil }
                return (rect, upper - lower + 1, range.lowerBound)
            }
            .sorted { lhs, rhs in
                lhs.overlap == rhs.overlap ? lhs.start < rhs.start : lhs.overlap > rhs.overlap
            }
            .first?.rect.paneID
    }

    /// All divider segments in one direction. The algorithm is fully symmetric between the two directions, reused via four projection closures.
    ///
    /// Criterion: cell `i` at position `k` is a divider cell if and only if **panes press on it from both sides**.
    /// One side is not enough — the end edge +1 of a pane at the window border also falls into candidate positions, but there is no
    /// pane outside, so that is not a divider. After classification take the maximal contiguous runs, and this step is where "segments rather than whole lines"
    /// lands: two subtrees are necessarily separated by one divider cell in the perpendicular direction, and continuity naturally breaks them apart.
    private func segments(
        axis: PaneDividerAxis, extent: Int,
        nearEdge: (PaneRect) -> Int, farEdge: (PaneRect) -> Int,
        span: (PaneRect) -> ClosedRange<Int>, sortKey: (PaneRect) -> Int
    ) -> [PaneDivider] {
        guard extent > 0 else { return [] }
        var result: [PaneDivider] = []
        for position in Set(panes.map { nearEdge($0) + 1 }).sorted() {
            let before = panes.filter { nearEdge($0) == position - 1 }
            let after = panes.filter { farEdge($0) == position + 1 }
            guard !before.isEmpty, !after.isEmpty else { continue }

            var start: Int?
            // Run one extra cell (`extent` itself is out of range): so the last segment gets a chance to close inside the loop,
            // without repeating the same closing code outside the loop.
            for index in 0...extent {
                let isDivider = index < extent
                    && before.contains { span($0).contains(index) }
                    && after.contains { span($0).contains(index) }
                if isDivider {
                    if start == nil { start = index }
                    continue
                }
                guard let begin = start else { continue }
                let range = begin...(index - 1)
                result.append(PaneDivider(
                    axis: axis, position: position, span: range,
                    before: sortedIDs(before, overlapping: range, span: span, key: sortKey),
                    after: sortedIDs(after, overlapping: range, span: span, key: sortKey)))
                start = nil
            }
        }
        return result
    }

    private func sortedIDs(_ rects: [PaneRect], overlapping range: ClosedRange<Int>,
                           span: (PaneRect) -> ClosedRange<Int>,
                           key: (PaneRect) -> Int) -> [String] {
        rects.filter { span($0).overlaps(range) }
            .sorted { key($0) < key($1) }
            .map(\.paneID)
    }
}
