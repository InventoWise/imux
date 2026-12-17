import AppKit
import Foundation
import SwiftTerm
import Testing

/// The foundation contract of Phase 1: SwiftTerm's `TerminalView` must be usable as a **pure renderer** —
/// bound to no process, with data fed by us and input coming out of the delegate and routed to tmux.
///
/// Design doc §14 asserts this, but Phase 0 only used the headless `Terminal` engine.
/// This group of tests turns the assertion into fact, and raises the alarm at once when a SwiftTerm upgrade breaks it.
///
/// Input coming out of the delegate (including CJK as UTF-8) and the size change callback are guarded by `IMuxUITests.CoordinatorTests`
/// through the production Coordinator; only "renders without binding a process" is kept here.
extension IntegrationSuite {
    @Suite("TerminalView contract")
    struct TerminalViewContractTests {
        /// An empty-implementation delegate: rendering doesn't depend on it, but the view needs one to match the production assembly.
        final class Sink: NSObject, TerminalViewDelegate {
            func send(source: TerminalView, data: ArraySlice<UInt8>) {}
            func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
            func setTerminalTitle(source: TerminalView, title: String) {}
            func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
            func scrolled(source: TerminalView, position: Double) {}
            func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
            func bell(source: TerminalView) {}
            func clipboardCopy(source: TerminalView, content: Data) {}
            func clipboardRead(source: TerminalView) -> Data? { nil }
            func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
            func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        }

        @MainActor
        private func makeView(cols: Int = 80, rows: Int = 24) -> (TerminalView, Sink) {
            var options = TerminalOptions.default
            options.cols = cols
            options.rows = rows
            // // Stay consistent with PaneTerminalSession: the default disagrees with tmux's wcwidth.
            options.regionalIndicatorWidth = .narrow
            let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 480),
                                    font: nil, options: options)
            let sink = Sink()
            view.terminalDelegate = sink
            return (view, sink)
        }

        /// Reads the rendering result. Skips wide-character continuation cells — the same treatment as TerminalSnapshot.plainText,
        /// otherwise Chinese text would be read with a space inserted after each character.
        @MainActor
        private func renderedRow(_ view: TerminalView, _ row: Int) -> String {
            let t = view.getTerminal()
            let line = t.getLine(row: row)
            return (0..<t.cols).compactMap { col -> String? in
                guard line?.getWidth(index: col) != 0 else { return nil }
                guard let data = t.getCharData(col: col, row: row) else { return " " }
                let ch = data.getCharacter()
                return ch == "\0" ? " " : String(ch)
            }.joined()
        }

        @MainActor
        @Test("Can be constructed and rendered without binding a process")
        func rendersWithoutAnyProcess() {
            let (view, _) = makeView()
            view.feed(text: "\u{1B}[32mHELLO_GUI\u{1B}[0m 中文测试")
            let row = renderedRow(view, 0)
            #expect(row.contains("HELLO_GUI"), "got: \(row.prefix(40))")
            #expect(row.contains("中文测试"), "wide-character rendering is abnormal: \(row.prefix(40))")
        }
    }
}
