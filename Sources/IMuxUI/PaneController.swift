import CoreGraphics
import Foundation
import Observation
import TmuxCore
import TmuxRender

/// One pane's data flow: output goes into the renderer, input goes back to tmux.
///
/// Three rules shape this class:
/// 1. Input is **forwarded verbatim**: TerminalView has already encoded it for its own mode, and encoding twice would lose extended keys and IME.
/// 2. **Close the stream** during rebuild (design doc §15.4): otherwise the capture starting point is wrong and the whole screen is misaligned.
/// 3. Handle only this pane's output: the event stream carries data for all panes.
///
/// **It does not manage size** (since Phase 3). In Phase 1/2 a window showed only one pane,
/// "view size = pane size = window size" coincided, so size naturally lived here.
/// After splits the three diverged: the view's pixel frame is decided by the rectangle tmux gives, the pane's cell count by tmux's
/// split, and only the **container's** cell count is something we can tell tmux. So sizing moved wholesale up to
/// `PaneGroupController`, and here only the metrics the view reports are forwarded as they are
/// (`onViewMetrics`): deriving the cell size needs them.
///
/// The `resize-pane -t <pane> -x -y` that was removed is a **silent weapon** under splits: measured,
/// `resize-pane -t %0 -x 80` in an 80-column split window reports no error and squeezes the neighbor to 1 column.
@MainActor
@Observable
public final class PaneController {
    /// Command outlet. A closure rather than a protocol: IMuxSession can only wire itself in after init,
    /// a protocol design would force a placeholder implementation and a swap, and a closure removes that step.
    public var sendCommand: ((String) -> Void)?

    /// The currently bound render target. Handed to PaneStateRestorer on rebuild.
    ///
    /// **Strong reference**: `bind` is the handover of ownership. The only production caller is
    /// `IMuxTerminalView.makeNSView`, which builds a sink on the spot, hands it over and keeps no reference;
    /// if this were weak the sink would die immediately, the rebuild would be skipped, increments dropped, and the UI go black.
    /// It is not a cycle: `TerminalViewSink` holds only a weak reference to `TerminalView`.
    public private(set) var sink: (any TerminalSink)?

    /// Notification that the sink is in place. On the GUI path the render target is handed over by `makeNSView` slightly later,
    /// and "close stream → rebuild → open stream" must wait until there is a sink; IMuxSession uses this hook
    /// to know this pane can finish its rebuild.
    public var onSinkBound: (() -> Void)?

    /// The moment just before input is sent. D1's lazy focus adds a command here to "make tmux's focus catch up";
    /// it must go through the same FIFO pipe as the input command so the re-select is guaranteed to arrive before the bytes.
    public var onBeforeInput: (() -> Void)?

    /// The arrow key just pressed was echoed verbatim by the foreground program as `^[[A` (see `RawEchoDetector`).
    public var onRawEcho: (() -> Void)?
    private var rawEcho = RawEchoDetector()

    /// Metrics reported by the view: cell counts and the pixels the grid occupies (see `TerminalViewCoordinator.onResize`).
    ///
    /// **Forward only, make no decisions here**. The sole reason to collect them is to derive the cell size
    /// (SwiftTerm's `cellDimension` is internal, so it can only be computed as grid pixels ÷ cell count),
    /// which the group-level layout needs. How many cells this pane's view has **does not mean** anyone
    /// should be resized: under splits it is just one piece of the grid.
    public var onViewMetrics: ((Int, Int, CGSize?) -> Void)?

    public private(set) var paneID: String?

    /// The natural cell count the view last reported. Kept as a fallback for the group level
    /// (when the first pane's view lays out before the container reports, it is the only size clue).
    public private(set) var pendingSize: (cols: Int, rows: Int)?

    /// Number of increments intercepted during the rebuild window. For diagnostics, and it lets "the stream is really closed" be asserted.
    public private(set) var withheldWhileRestoring = 0

    /// Initial value false: after binding and before the first rebuild completes, increments are not accepted, otherwise the first screen is misaligned.
    private var feedOpen = false

    /// The rebuild has been claimed. See `claimRestore()`.
    private var restoreClaimed = false

    /// This pane's command status marks (the dots and red bars in the left margin). Lives and dies with the controller: a new episode clears them,
    /// see `CommandMarks`.
    public let commandMarks = CommandMarks()
    /// Hover faint background for the command being edited.
    public let inputHover = InputHover()
    /// Underline for the mouse resting on a URL (`LinkHover`).
    public let linkHover = LinkHover()
    /// The title bar search field's search on this pane (`TerminalSearch`).
    public let search = TerminalSearch()
    /// Faint red background for error lines (`ErrorLineHighlight`, counts only when turned on in settings).
    public let errorHighlight = ErrorLineHighlight()

    public init() {}

    /// The one-time right to claim the rebuild.
    ///
    /// Two paths both reach the rebuild (the headless synchronous call and the GUI's `onSinkBound` asynchronous
    /// callback), and they can land in the same tick, so this is **test-and-set**,
    /// not "read a flag and then decide yourself". The latter leaves a window between the two paths,
    /// and hitting it means the same pane gets RIS + capture twice.
    /// - Returns: `true` = claimed, the caller must run it to completion; `false` = someone is already running it.
    public func claimRestore() -> Bool {
        guard !restoreClaimed else { return false }
        restoreClaimed = true
        return true
    }

    public func bind(sink: any TerminalSink) {
        self.sink = sink
        onSinkBound?()
    }

    public func adopt(paneID: String) {
        self.paneID = paneID
    }

    public func beginRestore() {
        feedOpen = false
        withheldWhileRestoring = 0
        restoreClaimed = false
    }

    public func endRestore() {
        feedOpen = true
    }

    public func handleOutput(pane: String, bytes: [UInt8]) {
        guard pane == paneID else { return }
        guard feedOpen else {
            withheldWhileRestoring += 1
            return
        }
        sink?.feed(bytes)
        if rawEcho.noteOutput(bytes, now: Date()) { onRawEcho?() }
    }

    /// Forward byte by byte. **Do not** translate 0x0D into `Enter` here:
    /// TerminalView has already encoded it for the pane's current mode, and encoding twice would lose extended keys and IME.
    public func handleInput(_ bytes: [UInt8]) {
        guard let paneID, !bytes.isEmpty else { return }
        rawEcho.noteInput(bytes, now: Date())
        onBeforeInput?()
        sendCommand?(TmuxInput.rawCommand(bytes, pane: paneID))
    }

    /// The few keys that must bypass byte-by-byte forwarding (currently only Shift+Enter) use the named-key channel.
    /// Measured: SwiftTerm sends the same `0d` for Shift+Enter and Enter, while Claude Code
    /// depends on telling them apart; a named key lets tmux encode per the pane's current mode.
    /// - Returns: whether it was handled. false means hand it back to the terminal's default encoding.
    @discardableResult
    public func handleSpecialKey(_ key: TerminalKey) -> Bool {
        guard let paneID else { return false }
        onBeforeInput?()
        sendCommand?(TmuxInput.keyCommand(key, pane: paneID))
        return true
    }

    /// View size change. **Sends no tmux command**: only bookkeeping and reporting, for reasons see the type comment.
    public func handleResize(cols: Int, rows: Int, viewSize: CGSize? = nil) {
        guard cols > 0, rows > 0 else { return }
        pendingSize = (cols, rows)
        onViewMetrics?(cols, rows, viewSize)
    }

    /// Align the terminal grid with tmux's rectangle.
    ///
    /// This is the **only** source of grid truth under splits: the view's pixel frame only decides how much room it takes,
    /// and once the cell count SwiftTerm computes from the frame is off by one from tmux's rectangle,
    /// every later incremental byte is drawn in the wrong column. `TerminalViewSink.resize` drives
    /// the underlying `Terminal` directly and does not trigger the sizeChanged callback, so it does not loop back into `handleResize`.
    public func applyServerGrid(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        sink?.resize(cols: cols, rows: rows)
    }

    public func detach() {
        paneID = nil
        feedOpen = false
    }
}
