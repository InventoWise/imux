import Foundation

/// Parsing of the layout string in `#{window_layout}` / `%layout-change`.
///
/// Only the classic format is accepted (`6b8b,100x30,0,0{...}`). Since tmux 3.8 there is also a JSON layout (`{"V":2,"L":{...}}`):
/// one-shot command-line clients get it by default, while control mode gets it only if the client flag `new-layouts` is set (measured on 3.8, 2026-10-22).
/// All iMux layouts come over the control connection without setting this flag — don't add it, and don't switch to reading layouts with a one-shot client.
///
/// **Why this parser was written after all** (Phase 3 explicitly decided not to write one at the start).
/// The judgment back then was "rectangles are enough" — rendering, hit testing and neighbors need only rectangles, and rectangles can be read directly from
/// `pane_left/top/right/bottom` of `list-panes`. That judgment was not wrong in itself;
/// what was wrong was the **cost estimate**: if geometry can only be read from snapshots, every pure size change has to run
/// a whole round of "event → reconcile debounce → three list round trips → apply". While dragging the window this round
/// is spread over every frame, and the manual acceptance said, verbatim, "still doesn't feel quite responsive".
///
/// And the `%layout-change` event **itself carries the complete layout**. iTerm2's tmux integration parses it
/// directly. What the parser buys: pure geometry changes cost zero round trips and zero debounce.
///
/// Syntax (`layout_dump` in tmux `layout-custom.c`):
/// ```text
/// layout   := checksum ',' cell
/// cell     := W 'x' H ',' x ',' y ( ',' paneID | '{' cells '}' | '[' cells ']' )
/// cells    := cell (',' cell)*
/// ```
/// `{}` is a left/right split, `[]` is a top/bottom split. **The number at the end of a leaf is the pane id, not the
/// pane index** — measured: after killing a middle pane the indexes are `0,1,2,3` while the leaves read
/// `0,4,3,2`, corresponding to `%0 %4 %3 %2`. Resolving by index would shift the whole layout after any kill-pane,
/// and report no error at all.
public enum TmuxLayout {
    /// - Returns: `nil` = this string is not a valid layout. **Better to reject the whole thing than parse partially**:
    /// half a layout means drawing too few or too many panes, and that reports no error.
    public static func parse(_ layout: String) -> WindowGrid? {
        var cursor = Cursor(Array(layout))
        // checksum: 4 hex digits + a comma. We do not verify it — verification exists to
        // reject hand-written bad layout strings (the input of `select-layout`), whereas we only read and never write.
        guard cursor.skipPastComma() else { return nil }
        var rects: [PaneRect] = []
        guard parseCell(&cursor, into: &rects), cursor.atEnd, !rects.isEmpty else {
            return nil
        }
        return WindowGrid(panes: rects)
    }

    private static func parseCell(_ cursor: inout Cursor, into rects: inout [PaneRect]) -> Bool {
        guard let width = cursor.number(), cursor.take("x"),
              let height = cursor.number(), cursor.take(","),
              let left = cursor.number(), cursor.take(","),
              let top = cursor.number(),
              width > 0, height > 0 else { return false }

        switch cursor.peek() {
        case "{":
            return parseChildren(&cursor, open: "{", close: "}", into: &rects)
        case "[":
            return parseChildren(&cursor, open: "[", close: "]", into: &rects)
        case ",":
            _ = cursor.take(",")
            guard let paneNumber = cursor.number() else { return false }
            rects.append(PaneRect(paneID: "%\(paneNumber)", left: left, top: top,
                                  right: left + width - 1, bottom: top + height - 1))
            return true
        default:
            // Neither a container nor a leaf — the layout string is broken here.
            return false
        }
    }

    private static func parseChildren(_ cursor: inout Cursor,
                                      open: Character, close: Character,
                                      into rects: inout [PaneRect]) -> Bool {
        guard cursor.take(open) else { return false }
        while true {
            guard parseCell(&cursor, into: &rects) else { return false }
            guard cursor.peek() == "," else { break }
            _ = cursor.take(",")
        }
        return cursor.take(close)
    }

    /// A cursor that does just enough. `Scanner` is not used: it handles lookahead such as "is the next character `{`"
    /// awkwardly, and this grammar tells containers from leaves entirely by lookahead.
    private struct Cursor {
        private let chars: [Character]
        private var index = 0

        init(_ chars: [Character]) { self.chars = chars }

        var atEnd: Bool { index >= chars.count }

        func peek() -> Character? { atEnd ? nil : chars[index] }

        mutating func take(_ expected: Character) -> Bool {
            guard peek() == expected else { return false }
            index += 1
            return true
        }

        mutating func skipPastComma() -> Bool {
            while !atEnd {
                let char = chars[index]
                index += 1
                if char == "," { return true }
            }
            return false
        }

        mutating func number() -> Int? {
            let start = index
            while !atEnd, chars[index].isNumber { index += 1 }
            guard index > start else { return nil }
            return Int(String(chars[start..<index]))
        }
    }
}

extension TmuxLayout {
    /// The zoomed pane in `%layout-change`. When flags (field 4) contain `Z`, the visible layout (field 3)
    /// is left with only the zoomed one (measured on tmux 3.6a: `%layout-change @0 6b8b,… a87d,100x30,0,0,0 *Z`).
    /// Returns nil when nothing is zoomed, or the visible layout does not parse to a single pane.
    public static func zoomedPane(flags: String, visibleLayout: String) -> String? {
        guard flags.contains("Z"), let visible = parse(visibleLayout),
              visible.panes.count == 1 else { return nil }
        return visible.panes[0].paneID
    }
}
