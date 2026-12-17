import CoreGraphics
import Foundation
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

@Suite("PaneController")
@MainActor
struct PaneControllerTests {
    /// Records the bytes fed in and the size changes, no real TerminalView needed.
    final class RecordingSink: TerminalSink {
        var fed: [UInt8] = []
        var lastSize: (cols: Int, rows: Int)?
        func feed(_ bytes: [UInt8]) { fed.append(contentsOf: bytes) }
        func resize(cols: Int, rows: Int) { lastSize = (cols, rows) }
        var text: String { String(decoding: fed, as: UTF8.self) }
    }

    final class CommandLog {
        var commands: [String] = []
    }

    /// Only writes to an external buffer. **Not held by the caller itself** — replicates the production binding:
    /// `IMuxTerminalView` builds a sink on the spot and hands it out.
    final class Buffer {
        var bytes: [UInt8] = []
        var text: String { String(decoding: bytes, as: UTF8.self) }
    }

    final class BufferWritingSink: TerminalSink {
        private let buffer: Buffer
        init(_ buffer: Buffer) { self.buffer = buffer }
        func feed(_ bytes: [UInt8]) { buffer.bytes.append(contentsOf: bytes) }
        func resize(cols: Int, rows: Int) {}
    }

    private func makeController() -> (PaneController, CommandLog) {
        let log = CommandLog()
        let controller = PaneController()
        controller.sendCommand = { log.commands.append($0) }
        return (controller, log)
    }

    /// The core of D2: no second encoding. TerminalView has already encoded it in its own mode,
    /// and translating it again into named keys would lose extended-key and IME information.
    @Test("control bytes are forwarded unchanged, not translated into named keys")
    func controlBytesAreNotReinterpreted() {
        let (controller, log) = makeController()
        controller.adopt(paneID: "%0")

        controller.handleInput([0x0D])                    // CR
        controller.handleInput([0x1B, 0x5B, 0x41])        // CSI A (up arrow)
        #expect(log.commands == ["send-keys -H -t %0 0d",
                                 "send-keys -H -t %0 1b 5b 41"])
    }

    /// T4's lazy focus relies on this order: the select command must be enqueued **before** the input command,
    /// otherwise the bytes arrive first with the focus following, and in between tmux's active window is still the old one.
    @Test("onBeforeInput fires before the input command")
    func onBeforeInputRunsBeforeInputCommand() {
        let (controller, log) = makeController()
        controller.adopt(paneID: "%0")
        controller.onBeforeInput = { log.commands.append("BEFORE") }

        controller.handleInput(Array("x".utf8))
        #expect(log.commands == ["BEFORE", "send-keys -H -t %0 78"])
    }

    @Test("onBeforeInput fires before the special-key command")
    func onBeforeInputRunsBeforeSpecialKeyCommand() {
        let (controller, log) = makeController()
        controller.adopt(paneID: "%0")
        controller.onBeforeInput = { log.commands.append("BEFORE") }

        controller.handleSpecialKey(.shiftEnter)
        #expect(log.commands == ["BEFORE", "send-keys -H -t %0 1b 0d"])
    }

    enum SilentInput: String, Sendable, CaseIterable {
        /// input is dropped rather than crashing when no pane is bound
        case withoutPane
        /// empty input produces no command
        case emptyInput
        /// input is no longer forwarded after detach
        case afterDetach
    }

    @Test("input produces no command in these cases", arguments: SilentInput.allCases)
    func inputProducesNoCommand(_ c: SilentInput) {
        let (controller, log) = makeController()
        switch c {
        case .withoutPane:
            controller.handleInput(Array("x".utf8))
        case .emptyInput:
            controller.adopt(paneID: "%0")
            controller.handleInput([])
        case .afterDetach:
            controller.adopt(paneID: "%0")
            controller.detach()
            controller.handleInput(Array("x".utf8))
        }
        #expect(log.commands.isEmpty)
    }

    /// The stream must be closed during a rebuild (design doc §15.4).
    @Test("increments during a rebuild are blocked and resume after the rebuild")
    func feedIsGatedDuringRestore() {
        let sink = RecordingSink()
        let (controller, _) = makeController()
        controller.bind(sink: sink)
        controller.adopt(paneID: "%0")

        controller.beginRestore()
        controller.handleOutput(pane: "%0", bytes: Array("DURING".utf8))
        #expect(sink.text.isEmpty, "bytes during the rebuild must not enter the renderer")
        #expect(controller.withheldWhileRestoring == 1)

        controller.endRestore()
        controller.handleOutput(pane: "%0", bytes: Array("AFTER".utf8))
        #expect(sink.text == "AFTER")
    }

    /// After binding and before the first rebuild completes it must not receive increments — otherwise the first screen is misaligned.
    @Test("the stream is closed by default after binding")
    func feedIsClosedBeforeFirstRestore() {
        let sink = RecordingSink()
        let (controller, _) = makeController()
        controller.bind(sink: sink)
        controller.adopt(paneID: "%0")

        controller.handleOutput(pane: "%0", bytes: Array("EARLY".utf8))
        #expect(sink.text.isEmpty)
    }

    /// Root cause regression: production code has only one binding, and what is handed over is a temporary object —
    /// `controller.bind(sink: TerminalViewSink(view: view))`, which the caller does not hold.
    /// If the sink were a weak reference it would be released on the spot: the rebuild skipped, increments dropped,
    /// and the UI a black that fills the window but has no content at all.
    ///
    /// The existing tests all escaped this by writing `let sink = RecordingSink()` —
    /// they verify behavior and never verified lifetime.
    @Test("when the caller does not hold the sink, output still reaches the renderer")
    func sinkOutlivesTheBindCall() {
        let buffer = Buffer()
        let (controller, _) = makeController()
        controller.bind(sink: BufferWritingSink(buffer))   // not held after handing over
        controller.adopt(paneID: "%0")
        controller.endRestore()

        controller.handleOutput(pane: "%0", bytes: Array("HELLO".utf8))

        #expect(controller.sink != nil, "the sink was released as soon as bind returned")
        #expect(buffer.text == "HELLO", "the output did not reach the renderer — the UI would be blank")
    }

    @Test("only receives this pane's output")
    func outputFromOtherPanesIsIgnored() {
        let sink = RecordingSink()
        let (controller, _) = makeController()
        controller.bind(sink: sink)
        controller.adopt(paneID: "%0")
        controller.endRestore()

        controller.handleOutput(pane: "%9", bytes: Array("OTHER".utf8))
        controller.handleOutput(pane: "%0", bytes: Array("MINE".utf8))
        #expect(sink.text == "MINE")
    }

    /// Where U2 lands: SwiftTerm (legacy state) sends the same bytes for Shift+Enter and Enter (both 0d),
    /// so this key must be intercepted. The payload is ESC-CR rather than the named key `S-Enter` — tmux would encode the latter
    /// as `0a`, and Claude Code in kitty state treats `0a` as submit (measured in the T7 acceptance).
    @Test("Shift+Enter is intercepted and sends ESC-CR")
    func shiftEnterSendsEscCr() {
        let (controller, log) = makeController()
        controller.adopt(paneID: "%5")

        let handled = controller.handleSpecialKey(.shiftEnter)
        #expect(handled)
        #expect(log.commands == ["send-keys -H -t %5 1b 0d"])
    }

    @Test("special keys are not swallowed when no pane is bound")
    func specialKeyWithoutPaneIsNotHandled() {
        let (controller, log) = makeController()
        #expect(controller.handleSpecialKey(.shiftEnter) == false,
                "the default encoding should be handed back when unbound, not silently swallow the key")
        #expect(log.commands.isEmpty)
    }
}
