import Foundation
import Testing
@testable import IMuxUI

/// Startup self-healing: release the pins left behind by the previous process.
///
/// tmux has no format variable that shows "this window was pinned" (measured: `#{window_manual}`
/// is always an empty string), so we can only tell by the marker we set ourselves: we cannot unpin everything, as that would also wipe out the size
/// the user made with `resize-window` themselves.
@MainActor
@Suite("Returning old pins")
struct WindowPinningTests {
    @Test("Parsing: keep only the window id", arguments: [
        // The format string emits an empty line for a window without the marker: that is just how tmux's `#{?…,…,}` behaves;
        // without filtering it out we would build `resize-window -A -t ` with an empty string.
        ("@0\n\n@4\n\n\n", ["@0", "@4"]),
        // Whitespace is tolerated too; anything not starting with @ is rejected
        ("  @2  \nbogus\n@7", ["@2", "@7"]),
    ])
    func parseMarkedWindowIDs(output: String, expected: [String]) {
        #expect(WindowPinning.markedWindowIDs(from: output) == expected)
    }

    @Test("Self-healing command: for every marked window unset the window-level window-size + clear the marker (without resize-window: it would leave manual behind)")
    func healCommands() {
        #expect(WindowPinning.healCommands(for: ["@0", "@4"]) == [
            "set -uw -t @0 window-size",
            "set -uw -t @0 @imux_pinned",
            "set -uw -t @4 window-size",
            "set -uw -t @4 @imux_pinned",
        ])
    }
}
