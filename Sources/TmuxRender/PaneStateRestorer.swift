import Foundation
import SwiftTerm
import TmuxCore

/// Rebuild the renderer's initial state when attaching to an already-running pane.
///
/// `capture-pane` restores only the screen **content**; the VT **state machine** (alt-screen, mouse modes,
/// DECAWM, DECCKM, scroll region…) must be inferred back from tmux's pane formats and injected as synthesized sequences.
/// Without this step, the screen attached to vim looks right, but goes wrong as soon as you scroll or exit.
public enum PaneStateRestorer {
    // The list of states that are not faithfully restored is in design doc §15.3 — that is the single authority; no copy in the code.

    public static let defaultHistoryLines = 2000

    /// Marked @MainActor: it drives the renderer, and the GUI renderer (TerminalView) may only be touched on the main thread.
    /// The awaits inside hop to the client actor and back, without blocking the main thread.
    @MainActor
    public static func restore(pane: TmuxPaneInfo,
                               into sink: any TerminalSink,
                               using client: TmuxControlClient,
                               historyLines: Int = defaultHistoryLines) async throws {
        sink.resize(cols: pane.width, rows: pane.height)

        // RIS: first reset the renderer to its initial state. State such as the keyboard encoding protocol (kitty flags)
        // cannot be restored by capture (§15.3), and when the same view is reused to switch sessions it would leak across sessions
        // — the kitty mode left by the previous pane turned Ctrl+C into `1b[99;5u`, which zsh cannot understand
        // (measured in T7 acceptance). SwiftTerm's RIS clears kitty flags including the stack,
        // and incidentally mouse modes, charset and margins; the following modeSequences then re-assert the
        // screen modes from tmux's real state.
        sink.feed(Array("\u{1B}c".utf8))

        if pane.alternateOn {
            // Three stages: main-screen history first → enter alt-screen → then the alt-screen content.
            // With the wrong order, the main screen would be empty when the application exits alt-screen.
            // Measured: when the pane is in alt-screen, `-a` gets the main screen and the default gets the alt screen.
            let primary = try await capture(pane: pane.paneID, otherBuffer: true,
                                            historyLines: historyLines, using: client)
            sink.feed(Array(primary.utf8))
            sink.feed(Array("\u{1B}[?1049h".utf8))
            let alternate = try await capture(pane: pane.paneID, otherBuffer: false,
                                              historyLines: 0, using: client)
            sink.feed(Array(alternate.utf8))
        } else {
            let content = try await capture(pane: pane.paneID, otherBuffer: false,
                                            historyLines: historyLines, using: client)
            sink.feed(Array(content.utf8))
        }

        sink.feed(Array(modeSequences(for: pane).utf8))
        // Cursor positioning goes last: injecting content and mode bits both move the cursor.
        sink.feed(Array("\u{1B}[\(pane.cursorY + 1);\(pane.cursorX + 1)H".utf8))
    }

    /// Synthesize the pane's mode bits into escape sequences. A pure function, testable offline.
    public static func modeSequences(for pane: TmuxPaneInfo) -> String {
        var out = ""

        out += pane.wrap ? "\u{1B}[?7h" : "\u{1B}[?7l"                    // DECAWM
        out += pane.cursorVisible ? "\u{1B}[?25h" : "\u{1B}[?25l"         // DECTCEM
        out += pane.applicationCursorKeys ? "\u{1B}[?1h" : "\u{1B}[?1l"   // DECCKM
        out += pane.originMode ? "\u{1B}[?6h" : "\u{1B}[?6l"              // DECOM
        out += pane.insertMode ? "\u{1B}[4h" : "\u{1B}[4l"                // IRM
        out += pane.applicationKeypad ? "\u{1B}=" : "\u{1B}>"             // DECKPAM/DECKPNM

        // DECSTBM uses 1-based row numbers.
        out += "\u{1B}[\(pane.scrollRegion.lowerBound + 1);\(pane.scrollRegion.upperBound + 1)r"

        // Mouse: turn everything off first, then on as needed, to avoid leaving the previous modes behind.
        out += "\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006l"
        switch pane.mouseMode {
        case .off:      break
        case .standard: out += "\u{1B}[?1000h"
        case .button:   out += "\u{1B}[?1002h"
        case .all:      out += "\u{1B}[?1003h"
        }
        if pane.mouseSGR, pane.mouseMode != .off { out += "\u{1B}[?1006h" }

        if !pane.title.isEmpty { out += "\u{1B}]0;\(pane.title)\u{1B}\\" }
        return out
    }

    /// Capture the pane content.
    /// - Parameter otherBuffer: pass `-a`. When the pane is in alt-screen it gets the main screen;
    ///   otherwise it gets the (usually empty) alternate screen. Confirmed by measurement on tmux 3.6a.
    private static func capture(pane: String, otherBuffer: Bool, historyLines: Int,
                                using client: TmuxControlClient) async throws -> String {
        // -e keeps colors and attributes. Do not add -J: it would collapse the line breaks.
        var command = "capture-pane -p -e"
        if otherBuffer { command += " -a" }
        if historyLines > 0 { command += " -S -\(historyLines)" }
        command += " -t \(pane)"

        let response = try await client.run(command)
        guard !response.isError else { return "" }
        // capture returns screen lines; joining them back with CRLF is what lets the renderer wrap correctly.
        return response.lines.joined(separator: "\r\n")
    }
}
