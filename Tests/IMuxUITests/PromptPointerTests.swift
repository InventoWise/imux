import AppKit
import Foundation
import SwiftTerm
import Testing
@testable import IMuxUI

@Suite("Command being edited: click to position immediately, hover tint")
@MainActor
struct PromptPointerTests {
    /// What zsh hook revision 3 emits: `A;cl=m` + prompt + `B` + input.
    private static let prompt = Array("\u{1B}]133;A;cl=m\u{07}~ % \u{1B}]133;B\u{07}echo hello world".utf8)

    private final class Recorder: TerminalViewDelegate {
        var bytes: [UInt8] = []
        func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes += data }
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }

    private func makeView() -> (FocusClaimingTerminalView, Recorder) {
        let view = FocusClaimingTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 240))
        view.hideScroller()
        view.getTerminal().semanticPromptClickBehavior = PromptClick.behavior
        let recorder = Recorder()
        view.terminalDelegate = recorder
        view.feed(byteArray: Self.prompt[...])
        return (view, recorder)
    }

    /// View coordinates of a cell's center (SwiftTerm's view is not flipped: y grows upward).
    private func point(col: Int, row: Int, in view: FocusClaimingTerminalView) -> NSPoint {
        let terminal = view.getTerminal()
        let size = view.getOptimalFrameSize().size
        let width = size.width / CGFloat(terminal.cols), height = size.height / CGFloat(terminal.rows)
        return NSPoint(x: (CGFloat(col) + 0.5) * width, y: view.frame.height - (CGFloat(row) + 0.5) * height)
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, clicks: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: 0,
                           context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    private let left = Array("\u{1B}[D".utf8)
    /// "~ % echo hello world": `w` is at column 15, the cursor at the end, column 20.
    private let worldCol = 15

    @Test("Click a character in the command: send arrow keys on release without waiting for the double-click interval; no repeat after the interval")
    func clickRoutesImmediately() async throws {
        let (view, recorder) = makeView()
        let at = point(col: worldCol, row: 0, in: view)
        view.mouseDown(with: mouse(.leftMouseDown, at: at))
        view.mouseUp(with: mouse(.leftMouseUp, at: at))
        #expect(recorder.bytes == Array(repeating: left, count: 5).flatMap { $0 })
        // SwiftTerm's own delayed routing (after 0.5 s) must not send it again.
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.2))
        #expect(recorder.bytes.count == left.count * 5)
    }

    @Test("Drag-select and the second click of a double-click send nothing; clicking on the prompt moves to the start of the command (existing SwiftTerm behavior)")
    func ignoresNonClicks() {
        let (view, recorder) = makeView()
        let at = point(col: worldCol, row: 0, in: view)
        view.mouseDown(with: mouse(.leftMouseDown, at: at, clicks: 2))
        view.mouseUp(with: mouse(.leftMouseUp, at: at, clicks: 2))
        view.mouseDown(with: mouse(.leftMouseDown, at: at))
        view.mouseDragged(with: mouse(.leftMouseDragged, at: point(col: 5, row: 0, in: view)))
        view.mouseUp(with: mouse(.leftMouseUp, at: point(col: 5, row: 0, in: view)))
        #expect(recorder.bytes.isEmpty)
        view.selectNone()
        let prompt = point(col: 0, row: 0, in: view)
        view.mouseDown(with: mouse(.leftMouseDown, at: prompt))
        view.mouseUp(with: mouse(.leftMouseUp, at: prompt))
        #expect(recorder.bytes == Array(repeating: left, count: 16).flatMap { $0 })
    }

    @Test("Hover: tint only while the mouse is over the command (including the cursor cell at the end); none over the prompt or after the command starts running")
    func hoverSpans() {
        let (view, _) = makeView()
        let terminal = view.getTerminal()
        // "~ % " takes columns 0–3, input 4–19, one extra cell at the end up to 21.
        let span = [InputSpan(row: 0, startCol: 4, endCol: 21)]
        #expect(InputHover.spans(in: terminal, hovering: Position(col: worldCol, row: 0)) == span)
        #expect(InputHover.spans(in: terminal, hovering: Position(col: 20, row: 0)) == span)
        #expect(InputHover.spans(in: terminal, hovering: Position(col: 1, row: 0)).isEmpty)
        #expect(InputHover.spans(in: terminal, hovering: Position(col: 30, row: 0)).isEmpty)
        #expect(InputHover.spans(in: terminal, hovering: Position(col: 5, row: 3)).isEmpty)

        let hover = InputHover()
        hover.move(to: Position(col: worldCol, row: 0), in: terminal)
        #expect(hover.spans == span)
        hover.move(to: nil, in: terminal)
        #expect(hover.spans.isEmpty)

        // Enter: after `C` the shell no longer waits for input.
        view.feed(byteArray: Array("\r\n\u{1B}]133;C\u{07}hello world\r\n".utf8)[...])
        #expect(InputHover.spans(in: terminal, hovering: Position(col: worldCol, row: 0)).isEmpty)
    }

    @Test("Wrapped long command: both lines get the tint, row numbers relative to the visible area")
    func hoverWrappedCommand() {
        let view = FocusClaimingTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 240))
        view.hideScroller()
        let terminal = view.getTerminal()
        terminal.semanticPromptClickBehavior = PromptClick.behavior
        let cols = terminal.cols
        let long = String(repeating: "x", count: cols + 5)
        view.feed(byteArray: Array("\u{1B}]133;A;cl=m\u{07}% \u{1B}]133;B\u{07}\(long)".utf8)[...])
        let spans = InputHover.spans(in: terminal, hovering: Position(col: 3, row: 1))
        #expect(spans == [InputSpan(row: 0, startCol: 2, endCol: cols), InputSpan(row: 1, startCol: 0, endCol: 8)])
    }
}
