import Foundation
import Observation
import SwiftTerm

/// One match in the terminal, in visible-area coordinates (which row, starting from which cell, how many cells). A wide character (CJK) takes two cells.
/// `glyphs` holds each character of this match and its starting cell (after the highlight covers the original text it must be redrawn as is).
struct TerminalSearchHit: Equatable, Sendable {
    struct Glyph: Equatable, Sendable {
        let text: String
        let col: Int
        let width: Int
    }
    let row: Int
    let col: Int
    let width: Int
    var glyphs: [Glyph] = []
    var isCurrent = false
}

/// Search of one pane by the title bar search field (owner decision, 2026-10-26): highlights all matches in the visible area, ↩ / ⇧↩ jumps to the next / previous.
///
/// - The highlight is drawn by ourselves (`TerminalSearchOverlay`, the same layer as the command bands): SwiftTerm only has "find next and select", with no highlight-all,
///   and does not expose the position of the current one. Solid background + redrawn dark text (like a browser's find), conspicuous in both light and dark mode; the current one turns orange.
/// - The visible-area highlight is computed per cell and recomputed at the same moments as the command bands (output, scrollback scroll, resize), within milliseconds.
/// - All matches (count, jump) are computed per line over the whole buffer (`getBufferAsData`, screen + local scrollback), with line numbers in the same coordinate as `yDisp`;
///   while output keeps coming it is computed at most once per `fullScanInterval` seconds. What is searched is the content in the renderer (`IMuxTerminalView` keeps 5000 lines),
///   not tmux's whole history.
@MainActor
@Observable
public final class TerminalSearch {
    public var query = "" {
        didSet {
            guard query != oldValue else { return }
            currentMatch = nil
            rescan()
        }
    }
    private(set) var hits: [TerminalSearchHit] = []
    /// Which one is current (1-based; 0 = not jumped yet) and the total.
    private(set) var current = 0
    private(set) var total = 0
    /// Incremented on ⌘F; the search field grabs focus when it sees the change.
    var focusRequest = 0

    @ObservationIgnored weak var view: TerminalView?
    /// The number of matches on each buffer line (only lines that have any, ascending by line number).
    @ObservationIgnored private var rowCounts: [(row: Int, count: Int)] = []
    /// The current one: buffer line number + which match in this line (0-based).
    @ObservationIgnored private var currentMatch: (row: Int, ordinal: Int)?
    @ObservationIgnored private var recomputeScheduled = false
    @ObservationIgnored private var lastFullScan = Date.distantPast
    static let fullScanInterval: TimeInterval = 0.3

    public init() {}

    func next() { jump(forward: true) }
    func previous() { jump(forward: false) }

    private func jump(forward: Bool) {
        guard let terminal = view?.getTerminal(), !query.isEmpty else { return }
        rescan()
        let all = rowCounts.flatMap { entry in (0..<entry.count).map { (row: entry.row, ordinal: $0) } }
        guard !all.isEmpty else { return }
        let top = terminal.buffer.yDisp
        let index: Int
        if let currentMatch, let at = all.firstIndex(where: { $0 == currentMatch }) {
            index = (at + (forward ? 1 : all.count - 1)) % all.count
        } else if forward {
            // First press: find the first one from the top of the screen downward (nearest, do not jump back to the buffer start).
            index = all.firstIndex { $0.row >= top } ?? 0
        } else {
            index = all.lastIndex { $0.row < top + terminal.rows } ?? all.count - 1
        }
        let target = all[index]
        currentMatch = target
        // If not in the visible area scroll to it, placing it mid-screen (same as SwiftTerm's findNext).
        if target.row < top || target.row >= top + terminal.rows {
            view?.scrollTo(row: max(0, target.row - terminal.rows / 2))
        }
        updateCounts()
        recompute()
    }

    /// Output arrived: merge into the next main-loop turn before computing (one batch of `%output` computes once), and the scan of the whole buffer is further throttled by interval.
    func scheduleRecompute() {
        guard !query.isEmpty, !recomputeScheduled else { return }
        recomputeScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recomputeScheduled = false
                if Date().timeIntervalSince(self.lastFullScan) >= Self.fullScanInterval { self.rescan() } else { self.recompute() }
            }
        }
    }

    /// Rescan the whole buffer (for the count and jumping), then compute the visible area.
    private func rescan() {
        lastFullScan = Date()
        if let terminal = view?.getTerminal(), !query.isEmpty {
            rowCounts = Self.rowCounts(in: terminal, query: query)
        } else {
            rowCounts = []
        }
        if let match = currentMatch,
           !rowCounts.contains(where: { $0.row == match.row && $0.count > match.ordinal }) {
            currentMatch = nil   // output pushed that line away / changed it
        }
        updateCounts()
        recompute()
    }

    private func updateCounts() {
        let newTotal = rowCounts.reduce(0) { $0 + $1.count }
        var newCurrent = 0
        if let match = currentMatch {
            newCurrent = rowCounts.prefix { $0.row < match.row }.reduce(0) { $0 + $1.count } + match.ordinal + 1
        }
        if newTotal != total { total = newTotal }
        if newCurrent != current { current = newCurrent }
    }

    func recompute() {
        var next: [TerminalSearchHit] = []
        if let terminal = view?.getTerminal(), !query.isEmpty {
            next = Self.visibleHits(in: terminal, query: query)
            if let match = currentMatch {
                let row = match.row - terminal.buffer.yDisp
                var ordinal = 0
                for i in next.indices where next[i].row == row {
                    if ordinal == match.ordinal { next[i].isCurrent = true }
                    ordinal += 1
                }
            }
        }
        // @Observable notifies even on an equal assignment (memory: observable-notifies-on-equal-assign).
        if next != hits { hits = next }
    }

    /// Matches per line of the whole buffer (the one the current screen is in). Line numbers use the same coordinate as `buffer.yDisp`.
    static func rowCounts(in terminal: Terminal, query: String) -> [(row: Int, count: Int)] {
        let text = String(decoding: terminal.getBufferAsData(), as: UTF8.self)
        var result: [(row: Int, count: Int)] = []
        for (row, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let count = matches(Array(line), query: query).count
            if count > 0 { result.append((row, count)) }
        }
        return result
    }

    static func visibleHits(in terminal: Terminal, query: String) -> [TerminalSearchHit] {
        var hits: [TerminalSearchHit] = []
        for row in 0..<terminal.rows {
            guard let line = terminal.getLine(row: row) else { continue }
            var cells: [TerminalSearchHit.Glyph] = []
            for col in 0..<min(line.count, terminal.cols) {
                let data = line[col]
                guard data.width > 0 else { continue }   // the cell after a wide character
                let character = data.getCharacter()
                cells.append(.init(text: character == "\0" ? " " : String(character), col: col, width: Int(data.width)))
            }
            for match in matches(cells.map { Character($0.text) }, query: query) {
                let glyphs = Array(cells[match])
                let first = glyphs[0], last = glyphs[glyphs.count - 1]
                hits.append(TerminalSearchHit(row: row, col: first.col, width: last.col + last.width - first.col,
                                              glyphs: glyphs))
            }
        }
        return hits
    }

    /// Non-overlapping matches in a line of characters (character index ranges), case-insensitive. Pure function.
    static func matches(_ characters: [Character], query: String) -> [Range<Int>] {
        // Compare the lowercased strings character by character, without converting back to Character: some letters become more than one glyph when lowercased, and `Character(_:)` would crash.
        let needle = query.map { String($0).lowercased() }
        guard !needle.isEmpty, characters.count >= needle.count else { return [] }
        let hay = characters.map { String($0).lowercased() }
        var result: [Range<Int>] = []
        var i = 0
        while i + needle.count <= hay.count {
            if hay[i..<(i + needle.count)].elementsEqual(needle) {
                result.append(i..<(i + needle.count))
                i += needle.count
            } else {
                i += 1
            }
        }
        return result
    }
}
