import AppKit
import SwiftTerm
import Testing
@testable import IMuxUI

@Suite("TerminalView Coordinator")
@MainActor
struct CoordinatorTests {
    private func makeView() -> TerminalView {
        var options = TerminalOptions.default
        options.cols = 80
        options.rows = 24
        options.regionalIndicatorWidth = .narrow
        return TerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 480),
                            font: nil, options: options)
    }

    /// Input is sent out through the callback as UTF-8 unchanged. The CJK case: text committed by an IME also goes through
    /// insertText → delegate.send, so it also covers the client side of the input method chain.
    @Test("input is sent through the callback as UTF-8", arguments: ["hi", "你好"])
    func inputReachesCallback(text: String) {
        var captured: [UInt8] = []
        let coordinator = TerminalViewCoordinator()
        coordinator.onInput = { captured.append(contentsOf: $0) }
        let view = makeView()
        view.terminalDelegate = coordinator

        view.insertText(text, replacementRange: NSRange(location: 0, length: 0))
        #expect(captured == Array(text.utf8))
    }

    /// The callback also carries the view bounds — letterbox needs it to derive the cell metrics.
    @Test("size changes are sent through the callback along with the view bounds")
    func resizeReachesCallback() throws {
        var reported: (cols: Int, rows: Int, size: CGSize)?
        let coordinator = TerminalViewCoordinator()
        coordinator.onResize = { cols, rows, size in reported = (cols, rows, size) }
        let view = makeView()
        view.terminalDelegate = coordinator

        view.frame = CGRect(x: 0, y: 0, width: 400, height: 240)
        // `try #require` rather than `try? #require` + a later `!= nil`: the latter compiles to a
        // "redundant #require" warning, and with no callback the two lines below would keep running on placeholder values like `?? 99` / `?? 0`
        // — the criterion lands on a placeholder, and whoever reads the failure message has to take a detour to find out
        // where it really broke. With no callback we stop on this very line.
        let got = try #require(reported, "frame change did not call back onResize")
        #expect(got.cols < 80, "columns should decrease after shrinking, got \(got.cols)")
        #expect(got.size.width > 0, "bounds were not passed out, letterbox cannot derive the cell size")
    }

    /// Replicates the one-line binding in `IMuxTerminalView.makeNSView`. It is the only sink source in
    /// product code, with no second holder — it must outlive the bind call, otherwise the whole UI has no content.
    @Test("the TerminalViewSink handed to PaneController is not released early")
    func terminalViewSinkSurvivesBinding() {
        let controller = PaneController()
        let view = makeView()

        controller.bind(sink: TerminalViewSink(view: view))

        let sink = controller.sink
        #expect(sink != nil, "the sink was released on the spot, the output has nowhere to go")
        sink?.feed(Array("PAINTED".utf8))
        #expect(view.getTerminal().getLine(row: 0)?.translateToString()
            .hasPrefix("PAINTED") == true, "the bytes were not painted into the terminal buffer")
    }

    @Test("title and bell are sent through the callback")
    func titleAndBellReachCallbacks() {
        var title: String?
        var rang = false
        let coordinator = TerminalViewCoordinator()
        coordinator.onTitle = { title = $0 }
        coordinator.onBell = { rang = true }
        let view = makeView()
        view.terminalDelegate = coordinator

        view.feed(text: "\u{1B}]0;my-title\u{1B}\\")
        view.feed(text: "\u{07}")
        #expect(title == "my-title")
        #expect(rang)
    }

    /// Must not crash when no callback is installed — this state briefly appears at the moment of switching sessions.
    @Test("safe when no callback is installed")
    func missingCallbacksAreSafe() {
        let coordinator = TerminalViewCoordinator()
        let view = makeView()
        view.terminalDelegate = coordinator
        view.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        view.frame = CGRect(x: 0, y: 0, width: 200, height: 120)
        view.feed(text: "\u{07}")
    }
}
