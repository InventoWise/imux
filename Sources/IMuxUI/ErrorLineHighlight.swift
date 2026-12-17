import Foundation
import Observation
import SwiftTerm
import SwiftUI
import TmuxCore

/// A light red background on error lines in the terminal's visible area (Settings "General → Terminal", off by default; owner decision, 2026-11-02).
///
/// Only a layer of background color is laid on, with no change to text color: colors the program applied are kept as they are, and a false positive (a log from `cat`, data printed verbatim)
/// merely gets an extra faint background and never turns the screen content into something the program never printed. The criterion is the same one as the sidebar "error while running"
/// (`PaneErrorOutput.errorRows`: ERROR / FATAL / Error: / panic: / Traceback at the start of a line).
/// It recomputes at the same moments as the terminal search highlight (output, scrollback scrolling, resizing), coalesced into the next main-loop turn, and does nothing when off.
@MainActor
@Observable
public final class ErrorLineHighlight {
    /// The rows in the visible area to draw a background on (0-based).
    private(set) var rows: [Int] = []

    var isEnabled = false {
        didSet {
            guard isEnabled != oldValue else { return }
            recompute()
        }
    }

    @ObservationIgnored weak var view: TerminalView?
    @ObservationIgnored private var recomputeScheduled = false

    public init() {}

    func scheduleRecompute() {
        guard isEnabled, !recomputeScheduled else { return }
        recomputeScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recomputeScheduled = false
                self.recompute()
            }
        }
    }

    func recompute() {
        var next: [Int] = []
        if isEnabled, let terminal = view?.getTerminal() {
            next = PaneErrorOutput.errorRows(in: Self.visibleLines(in: terminal))
        }
        // @Observable notifies even when assigned an equal value (memory: observable-notifies-on-equal-assign).
        if next != rows { rows = next }
    }

    /// The text of each row in the visible area (the cell after a wide character is skipped, an empty cell counts as a space), the same kind of row that tmux `#{C:}` searches.
    static func visibleLines(in terminal: Terminal) -> [String] {
        (0..<terminal.rows).map { row in
            guard let line = terminal.getLine(row: row) else { return "" }
            var text = ""
            for col in 0..<min(line.count, terminal.cols) {
                let data = line[col]
                guard data.width > 0 else { continue }
                let character = data.getCharacter()
                text.append(character == "\0" ? " " : character)
            }
            return text
        }
    }
}

/// Draws only: a full-row-wide light red background laid over the text (the same layer as command bands, so it can only be faint).
struct ErrorLineHighlightOverlay: View {
    let highlight: ErrorLineHighlight
    let cell: CGSize
    let width: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(highlight.rows, id: \.self) { row in
                Rectangle()
                    .fill(IMuxColor.errorLine)
                    .frame(width: width, height: cell.height)
                    .offset(y: CGFloat(row) * cell.height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
