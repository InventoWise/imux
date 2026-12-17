import Foundation

/// Parsing of `netstat -anv -p tcp`. **Runs only when lsof comes back empty-handed** — it covers the whole
/// table (measured 39 entries vs lsof's 33) but the column format contains process names with spaces
/// (`Cursor Helper (P:23317`), so parsing is brittle. Let the brittle one carry only the 5% it must carry.
///
/// Locating technique: the line ends with a fixed 8 columns of hex/numbers,
/// （`state options gencnt flags flags1 usecnt rtncnt fltrs`），
/// `process:pid` is the 9th token from the end, and the pid is whatever follows the last colon.
/// **If any of those 8 columns is not hex, the format is judged unrecognized** — return `.unparseable`,
/// and don't produce a possibly wrong pid. Better to say "don't know".
public enum NetstatOutput {
    public enum Result: Equatable, Sendable {
        case listeners([Int32])
        case unparseable(String)
    }

    private static let tailColumns = 8

    public static func listeners(onPort port: Int, in text: String) -> Result {
        var pids: [Int32] = []
        var sawUnparseableRow = false

        for line in text.split(separator: "\n") {
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            // First recognize "this is a LISTEN line for this port", **then** validate the trailing column structure.
            // In the other order, "not enough columns" would be taken as "not a data row" and silently skipped —
            // so a format change would masquerade as `.listeners([])`, i.e. "nobody occupies it".
            guard cols.count >= 6, cols.contains("LISTEN") else { continue }
            guard localPort(cols[3]) == port else { continue }

            guard cols.count >= tailColumns + 2 else { sawUnparseableRow = true; continue }
            let tail = cols.suffix(tailColumns)
            guard tail.allSatisfy({ $0.allSatisfy(\.isHexDigit) }) else {
                sawUnparseableRow = true; continue
            }
            let token = cols[cols.count - tailColumns - 1]
            guard let colon = token.lastIndex(of: ":"),
                  let pid = Int32(token[token.index(after: colon)...]), pid > 0 else {
                sawUnparseableRow = true; continue
            }
            if !pids.contains(pid) { pids.append(pid) }
        }

        if sawUnparseableRow && pids.isEmpty {
            return .unparseable(L10n.tr("Unrecognized last column", comment: "netstat parse error"))
        }
        return .listeners(pids)
    }

    /// `*.13000` / `127.0.0.1.13000` / `::1.63196` all take what follows the last dot.
    private static func localPort(_ column: Substring) -> Int? {
        guard let dot = column.lastIndex(of: ".") else { return nil }
        return Int(column[column.index(after: dot)...])
    }
}
