import Foundation
import SwiftTerm

/// A pane's terminal engine instance.
/// Each pane must own its Terminal state exclusively — sharing would cause cross-contamination.
///
/// SwiftTerm's Terminal is not Sendable. Since Phase 1 the renderer is accessed uniformly on the main thread
/// (the GUI's TerminalView may only be touched on the main thread anyway), so it is marked @MainActor rather than adding a lock —
/// a lock can guarantee no crash, but cannot guarantee "what is read is a consistent frame".
@MainActor
public final class PaneTerminalSession {
    public let paneID: String
    private let _terminal: Terminal
    private let sink: Sink

    /// SwiftTerm requires a delegate; in the headless case we only need to accept the write-backs.
    private final class Sink: TerminalDelegate {
        var pendingReplies: [UInt8] = []
        func send(source: Terminal, data: ArraySlice<UInt8>) {
            // Terminal replies (e.g. DA / DSR) are not sent back to tmux in the spike; just record them for later reference.
            pendingReplies.append(contentsOf: data)
        }
    }

    public init(paneID: String, cols: Int, rows: Int) {
        self.paneID = paneID
        let sink = Sink()
        self.sink = sink
        var options = TerminalOptions.default
        options.cols = cols
        options.rows = rows
        // History is kept by tmux (design doc §19); the renderer keeps only the visible window plus a little cache.
        options.scrollback = 5000
        // Must be set to .narrow. SwiftTerm's documentation says verbatim: "matches system wcwidth() … avoids cursor
        // divergence with tmux", and the default `.wide` is exactly the one that disagrees with tmux.
        // Without this line, emoji and CJK rows get misplaced cursors, and the symptom is
        // "characters right, colors right, positions wrong", whose root cause is extremely hard to locate.
        options.regionalIndicatorWidth = .narrow
        self._terminal = Terminal(delegate: sink, options: options)
    }

    public func feed(_ bytes: [UInt8]) {
        _terminal.feed(byteArray: bytes)
    }

    public func feed(_ text: String) {
        _terminal.feed(text: text)
    }

    public func resize(cols: Int, rows: Int) {
        _terminal.resize(cols: cols, rows: rows)
    }

    public var snapshot: TerminalSnapshot {
        TerminalSnapshot(terminal: _terminal)
    }
}

extension PaneTerminalSession: TerminalSink {}
