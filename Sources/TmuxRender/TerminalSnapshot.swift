import Foundation
import SwiftTerm

public struct CellDiff: Sendable, Equatable, CustomStringConvertible {
    public let row: Int
    public let column: Int
    public let expected: String
    public let actual: String
    public let attributeMatches: Bool

    public var description: String {
        "(\(row),\(column)) expected \(expected.debugDescription) " +
        "got \(actual.debugDescription)\(attributeMatches ? "" : " [attr mismatch]")"
    }
}

/// A per-cell snapshot of the Terminal buffer, for golden fidelity comparison.
public struct TerminalSnapshot: @unchecked Sendable, Equatable {
    /// Holds the Attribute directly (it is itself Equatable, Hashable).
    /// Do not degrade to comparing hashValue — hash collisions would silently mask attribute differences,
    /// and the whole point of this snapshot is to catch attribute differences.
    ///
    /// Attribute is a pure value type, but SwiftTerm has not yet marked it Sendable,
    /// so @unchecked here explicitly takes on that judgment.
    public struct Cell: @unchecked Sendable, Equatable {
        public let character: String
        public let attribute: Attribute
        /// A wide character (CJK/emoji) occupies two cells, and the width of the second cell is 0.
        /// plainText must skip it, otherwise "中文" would become "中 文",
        /// and any text-based search and assertion would break.
        public let width: Int
    }

    public let cells: [[Cell]]
    public let cursorX: Int
    public let cursorY: Int
    public let rows: Int
    public let cols: Int

    public init(terminal: Terminal) {
        let rows = terminal.rows
        let cols = terminal.cols
        var grid: [[Cell]] = []
        grid.reserveCapacity(rows)
        for row in 0..<rows {
            var line: [Cell] = []
            line.reserveCapacity(cols)
            let bufferLine = terminal.getLine(row: row)
            for col in 0..<cols {
                if let data = terminal.getCharData(col: col, row: row) {
                    let ch = data.getCharacter()
                    line.append(Cell(character: ch == "\0" ? " " : String(ch),
                                     attribute: data.attribute,
                                     width: bufferLine?.getWidth(index: col) ?? 1))
                } else {
                    // Fallback for an out-of-bounds cell. CharData.defaultAttr is internal,
                    // CharData.Null is a static var (not concurrency-safe);
                    // Attribute.empty is a public static let, the only constant usable here.
                    line.append(Cell(character: " ", attribute: Attribute.empty, width: 1))
                }
            }
            grid.append(line)
        }
        self.cells = grid
        let location = terminal.getCursorLocation()
        self.cursorX = location.x
        self.cursorY = location.y
        self.rows = rows
        self.cols = cols
    }

    public var plainText: String {
        cells.map { row in
            row.filter { $0.width != 0 }        // skip the continuation cells of wide characters
               .map(\.character).joined()
               .trimmingTrailingSpaces()
        }.joined(separator: "\n")
    }

    /// Compare cell by cell. A different character counts as one diff; the same character with different attributes is also recorded,
    /// and the caller decides whether that counts as a failure (a color difference and a character difference differ in severity).
    public func diff(_ other: TerminalSnapshot) -> [CellDiff] {
        var result: [CellDiff] = []
        let rowCount = Swift.min(rows, other.rows)
        let colCount = Swift.min(cols, other.cols)
        for row in 0..<rowCount {
            for col in 0..<colCount {
                let a = cells[row][col]
                let b = other.cells[row][col]
                guard a.character != b.character || a.attribute != b.attribute else { continue }
                result.append(CellDiff(row: row, column: col,
                                       expected: a.character, actual: b.character,
                                       attributeMatches: a.attribute == b.attribute))
            }
        }
        return result
    }
}

extension String {
    func trimmingTrailingSpaces() -> String {
        var s = self
        while s.hasSuffix(" ") { s.removeLast() }
        return s
    }
}
