import AppKit
import Observation
import SwiftTerm
import SwiftUI

// Treat the command line being edited as an input box: a single click positions the cursor immediately, hovering floats a light background and the cursor becomes an I-beam
// (modeled on the rename effect of the session name at the top, `SessionTitleField`).

/// The cell span `[startCol, endCol)` that the command being edited occupies in the visible area; `row` is the visible-area row number.
struct InputSpan: Equatable, Identifiable {
    let row: Int
    let startCol: Int
    let endCol: Int
    var id: Int { row }
}

/// Whether the mouse rests on the command being edited and, while resting, which cells that command occupies. Lives and dies with `PaneController`.
@MainActor
@Observable
public final class InputHover {
    private(set) var spans: [InputSpan] = []
    /// The cell under the mouse (absolute buffer row). nil = the mouse is not on this terminal.
    @ObservationIgnored private(set) var pointer: Position?
    @ObservationIgnored private var updateScheduled = false

    public init() {}

    var isHovering: Bool { !spans.isEmpty }

    /// The mouse moved.
    func move(to pointer: Position?, in terminal: Terminal) {
        guard pointer != self.pointer else { return }
        self.pointer = pointer
        update(terminal)
    }

    /// Output changed the screen (typing, shell redraw): recompute while the mouse rests, so the light background follows the command as it grows or shrinks.
    func scheduleUpdate(_ terminal: @escaping @MainActor () -> Terminal?) {
        guard pointer != nil, !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateScheduled = false
                if let terminal = terminal() { self.update(terminal) }
            }
        }
    }

    func update(_ terminal: Terminal) {
        let next = pointer.map { Self.spans(in: terminal, hovering: $0) } ?? []
        // @Observable notifies even on an equal assignment.
        if next != spans { spans = next }
    }

    /// Cell spans of each line of this command (visible-area row numbers) while the mouse is on the command being edited; otherwise empty.
    ///
    /// "Being edited" uses the same criterion as click positioning: the shell is waiting for input (after `B`, before `C`) and click-to-move is allowed
    /// (`cl=m`) -- `mightRouteSemanticPromptClick` is exactly the public entry to this SwiftTerm criterion.
    static func spans(in terminal: Terminal, hovering pointer: Position) -> [InputSpan] {
        guard terminal.mightRouteSemanticPromptClick(modifiers: PromptClick.modifiers,
                                                    snapshot: PromptClick.snapshot),
              let origin = terminal.activeSemanticPromptOrigin else { return [] }
        var rows: [(row: Int, start: Int, end: Int)] = []
        var row = origin.row
        // Prompt group: first line, plus soft-wrapped lines and continuation lines (PS2 lines of a multi-line command). Look at 50 lines at most.
        while row < origin.row + 50, let line = terminal.bufferLine(atRow: row) {
            if row > origin.row, !line.isWrapped {
                let kind = terminal.semanticRowKind(at: row)
                guard kind == .continuation || kind == .secondary else { break }
            }
            let input = (0..<terminal.cols).filter {
                terminal.semanticContent(at: Position(col: $0, row: row)) == .input
            }
            // One extra cell at the end: the cell where the cursor rests at the end of the command; clicking there = move to the end.
            if let first = input.first, let last = input.last {
                rows.append((row, first, min(last + 2, terminal.cols)))
            }
            row += 1
        }
        guard rows.contains(where: { $0.row == pointer.row && (($0.start)..<$0.end).contains(pointer.col) })
        else { return [] }
        let top = terminal.getTopVisibleRow()
        return rows.compactMap { entry in
            let visible = entry.row - top
            guard visible >= 0, visible < terminal.rows else { return nil }
            return InputSpan(row: visible, startCol: entry.start, endCol: entry.end)
        }
    }
}

/// Click positioning does not wait for the double-click interval.
///
/// SwiftTerm's own routing waits another `NSEvent.doubleClickInterval` (default 0.5 s) after mouse-up before sending arrow keys,
/// so that a double-click word selection can cancel it (`MacTerminalView.mouseUp`); the wait is internal and cannot be changed. Measured: a shell
/// handles 70 arrow keys in only about 15ms (zsh 5.9 + user config, tmux 3.6, 2026-10-16), and the "it moves a second or two
/// after the click" the user feels is almost entirely this wait. Changed to: SwiftTerm's routing only accepts all four modifier keys held at once (effectively off),
/// and on mouse-up `FocusClaimingTerminalView` immediately calls its decision and conversion with the same modifier keys. On a double-click the first click
/// has already moved the cursor and the second selects the word as usual, consistent with an ordinary text field.
enum PromptClick {
    /// Modifier keys passed to SwiftTerm: its own delayed routing requires these four keys really held to go, which is the same as turning it off;
    /// we pass them when calling so as to pass its modifier-key check.
    static var modifiers: SemanticPromptClickModifiers { [.shift, .control, .option, .command] }
    static var behavior: SemanticPromptClickBehavior { .requireModifier(modifiers) }
    /// A clean single click: no drag, no selection before the press, not swallowed by the program's mouse reporting.
    static var snapshot: SemanticPromptPointerSnapshot {
        SemanticPromptPointerSnapshot(selectionWasActive: false, didDrag: false,
                                      clickCount: 1, pressWasSemanticEligible: true)
    }
}

extension FocusClaimingTerminalView {
    /// View coordinates -> buffer cell (absolute row). Same algorithm as SwiftTerm's `calculateMouseHit`;
    /// the cell size is derived back from `getOptimalFrameSize` (the scroller is hidden, no reserved width).
    func cell(at point: CGPoint) -> Position? {
        let terminal = getTerminal()
        let size = getOptimalFrameSize().size
        guard terminal.cols > 0, terminal.rows > 0, size.width > 0, size.height > 0,
              bounds.contains(point) else { return nil }
        let width = size.width / CGFloat(terminal.cols)
        let height = size.height / CGFloat(terminal.rows)
        let col = min(max(0, Int(point.x / width)), terminal.cols - 1)
        let row = min(max(0, Int((frame.height - point.y) / height)), terminal.rows - 1)
        return Position(col: col, row: row + terminal.getTopVisibleRow())
    }

    /// Mouse-up: a clean single click landing on the command being edited sends arrow keys immediately.
    func routePromptClick(_ event: NSEvent, press: PointerPress) {
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard press.clickCount == 1, !press.dragged, !press.selectionWasActive, flags.isEmpty,
              // The program enabled mouse reporting (vim, htop): the click belongs to the program.
              !(allowMouseReporting && getTerminal().mouseMode != .off),
              let hit = cell(at: convert(event.locationInWindow, from: nil)) else { return }
        if getTerminal().handleSemanticPromptClick(at: hit, modifiers: PromptClick.modifiers,
                                                  snapshot: PromptClick.snapshot) {
            setNeedsDisplay(bounds)
        }
    }

    /// Mouse move (forwarded by the local monitor in the window): update the hover background and cursor.
    ///
    /// Cursor: I-beam on the command, arrow elsewhere in the terminal -- the I-beam appears only where a click can enter editing; holding ⌘ on a URL gives a hand
    /// (⌘-click opens it, owner decision, 2026-10-26).
    /// Set on every move, not only on enter / exit: SwiftTerm's cursor rect resets it to the I-beam when the mouse enters the view.
    func trackPointer(_ event: NSEvent) {
        guard event.window === window, let hover = inputHover else { return }
        let point = convert(event.locationInWindow, from: nil)
        let inside = bounds.contains(point)
        // No light background while dragging a selection with a button held.
        let pointer = inside && NSEvent.pressedMouseButtons == 0 ? cell(at: point) : nil
        hover.move(to: pointer, in: getTerminal())
        updateLinkHover(at: inside ? point : nil)
        if inside { setPointerCursor(at: point, command: event.modifierFlags.contains(.command)) }
    }

    /// Only a modifier key was pressed / released, the mouse did not move: reset the cursor by the mouse's current position.
    func refreshPointerCursor(_ event: NSEvent) {
        guard event.window === window, let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(point) else { return }
        setPointerCursor(at: point, command: event.modifierFlags.contains(.command))
    }

    private func setPointerCursor(at point: NSPoint, command: Bool) {
        if command, link(atPoint: point) != nil {
            NSCursor.pointingHand.set()
        } else {
            (inputHover?.isHovering == true ? NSCursor.iBeam : NSCursor.arrow).set()
        }
    }
}

/// Gesture state at press: on release decide whether this was a clean single click.
struct PointerPress {
    var clickCount = 0
    var dragged = false
    var selectionWasActive = false
}

/// Hover background: rounded, no stroke, same color as the hover on the session name at the top (`IMuxColor.tabHover`). Drawn over the text, does not take clicks.
struct InputHoverOverlay: View {
    let hover: InputHover
    let cell: CGSize
    /// Same as `CommandBandsOverlay.bleed`.
    let bleed: CGFloat
    /// Extend slightly left and right so the text does not touch the edge.
    static let inset: CGFloat = 3

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(hover.spans) { span in
                RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
                    .fill(IMuxColor.tabHover)
                    .frame(width: cell.width * CGFloat(span.endCol - span.startCol) + Self.inset * 2,
                           height: cell.height)
                    .offset(x: bleed + cell.width * CGFloat(span.startCol) - Self.inset,
                            y: cell.height * CGFloat(span.row))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(.easeOut(duration: 0.08), value: hover.spans)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
