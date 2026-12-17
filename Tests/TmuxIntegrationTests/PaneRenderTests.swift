import Testing
import Foundation
import SwiftTerm
@testable import TmuxCore
@testable import TmuxRender

extension IntegrationSuite {
  @Suite("Pane rendering")
  @MainActor
  struct PaneRenderTests {
    /// Plain text fed in can be read back, which is covered together by the next one (`RED` text + color attributes).
    @Test func feedAppliesAnsiColour() {
        let session = PaneTerminalSession(paneID: "%0", cols: 80, rows: 24)
        session.feed(Array("\u{1B}[31mRED\u{1B}[0m".utf8))
        let snapshot = session.snapshot
        #expect(snapshot.plainText.contains("RED"))
        // // Attributes must really land on the cell, otherwise the golden diff could only compare characters, not colors.
        #expect(snapshot.cells[0][0].attribute != snapshot.cells[0][3].attribute)
    }

    @Test func cursorPositionTracked() {
        let session = PaneTerminalSession(paneID: "%0", cols: 80, rows: 24)
        session.feed(Array("\u{1B}[5;10H".utf8))   // CUP row 5 col 10 (1-based)
        #expect(session.snapshot.cursorX == 9)
        #expect(session.snapshot.cursorY == 4)
    }

    @Test func panesDoNotShareState() {
        let a = PaneTerminalSession(paneID: "%0", cols: 80, rows: 24)
        let b = PaneTerminalSession(paneID: "%1", cols: 80, rows: 24)
        a.feed(Array("AAA".utf8))
        b.feed(Array("BBB".utf8))
        #expect(a.snapshot.plainText.contains("AAA"))
        #expect(!a.snapshot.plainText.contains("BBB"))
        #expect(b.snapshot.plainText.contains("BBB"))
        #expect(!b.snapshot.plainText.contains("AAA"))
    }

    @Test func snapshotDiffFindsChangedCells() {
        let session = PaneTerminalSession(paneID: "%0", cols: 80, rows: 24)
        session.feed(Array("abc".utf8))
        let before = session.snapshot
        session.feed(Array("\u{1B}[1;1Hxbc".utf8))
        let diffs = before.diff(session.snapshot)
        #expect(diffs.count == 1)
        #expect(diffs.first?.column == 0)
        #expect(diffs.first?.row == 0)
    }

    @Test func identicalSnapshotsHaveNoDiff() {
        let a = PaneTerminalSession(paneID: "%0", cols: 40, rows: 10)
        let b = PaneTerminalSession(paneID: "%1", cols: 40, rows: 10)
        let payload = Array("\u{1B}[32mgreen\u{1B}[0m plain".utf8)
        a.feed(payload)
        b.feed(payload)
        #expect(a.snapshot.diff(b.snapshot).isEmpty)
    }

    /// A direct check of regionalIndicatorWidth = .narrow: after CJK and emoji the cursor position
    /// must agree with tmux's wcwidth calculation, otherwise T12 would fail for no reason on lines like these.
    @Test func wideCharactersDoNotDivergeCursor() {
        let session = PaneTerminalSession(paneID: "%0", cols: 80, rows: 24)
        session.feed(Array("你好".utf8))
        // // Two CJK characters occupy 2 columns each.
        #expect(session.snapshot.cursorX == 4, "CJK width calculation disagrees with tmux")
    }

    /// End to end: real tmux's %output is fed into the renderer, and the screen is correct.
    @Test func liveOutputRendersFromControlMode() async throws {
        let harness = try TmuxHarness()
        try harness.makeSession()
        defer { harness.kill() }

        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmuxPath, socketName: harness.socketName,
            sessionName: harness.sessionName, rows: 24, cols: 80))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let session = PaneTerminalSession(paneID: "%0", cols: 80, rows: 24)
        let marker = "RENDER_OK_\(Int.random(in: 1000...9999))"

        let pump = Task {
            for await message in client.events {
                if case .output(let pane, let bytes) = message, pane == "%0" {
                    session.feed(bytes)
                }
            }
        }
        defer { pump.cancel() }

        _ = try await client.run(TmuxInput.textCommand("echo \(marker)", pane: "%0"))
        _ = try await client.run(TmuxInput.keyCommand(.enter, pane: "%0"))

        var found = false
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(100))
            if session.snapshot.plainText.contains(marker) { found = true; break }
        }
        #expect(found, "marker did not appear on screen within 5 seconds")
    }
}
}
