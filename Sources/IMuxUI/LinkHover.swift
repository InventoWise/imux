import Observation
import SwiftTerm
import SwiftUI

/// Mouse resting on a URL in the terminal: draw an underline + faint background, hinting "⌘-click to open" (owner decision, 2026-10-26).
///
/// Do not use SwiftTerm's `linkHighlightMode = .hover`: in that mode a plain click opens the link without ⌘,
/// stealing the terminal's click-to-position-cursor and drag-to-select gestures. This only handles "visibly a link"; opening is still ⌘-click (same as iTerm, VS Code terminal).
@MainActor
@Observable
public final class LinkHover {
    /// Visible-area coordinates: which row, starting at which cell, spanning how many cells.
    struct Span: Equatable {
        let row: Int
        let col: Int
        let width: Int
    }

    private(set) var span: Span?

    public init() {}

    func set(_ next: Span?) {
        // @Observable notifies even on equal assignment: do not redraw the view while the mouse moves within the same link.
        if next != span { span = next }
    }

    /// The spot in this row where the link text covers cell `col` (wide characters counted by cell). A wrapped long link is drawn only when it lies entirely on this row.
    static func span(of link: String, row: Int, col: Int, in terminal: Terminal) -> Span? {
        guard let line = terminal.getLine(row: row) else { return nil }
        var cells: [(Character, Int, Int)] = []
        for c in 0..<min(line.count, terminal.cols) {
            let data = line[c]
            guard data.width > 0 else { continue }
            let character = data.getCharacter()
            cells.append((character == "\0" ? " " : character, c, Int(data.width)))
        }
        for match in TerminalSearch.matches(cells.map(\.0), query: link) {
            let first = cells[match.lowerBound], last = cells[match.upperBound - 1]
            let end = last.1 + last.2
            if (first.1..<end).contains(col) { return Span(row: row, col: first.1, width: end - first.1) }
        }
        return nil
    }
}

/// Underline and faint background for the hovered link (same layer as command bands and search highlights; coordinates are cells).
struct LinkHoverOverlay: View {
    let hover: LinkHover
    let cell: CGSize

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let span = hover.span {
                let width = CGFloat(span.width) * cell.width
                ZStack(alignment: .bottomLeading) {
                    RoundedRectangle(cornerRadius: 2).fill(IMuxColor.accentBg)
                    Rectangle().fill(IMuxColor.accent).frame(height: 1.5)
                }
                .frame(width: width, height: cell.height)
                .offset(x: CGFloat(span.col) * cell.width, y: CGFloat(span.row) * cell.height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
