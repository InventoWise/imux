import Testing
import Foundation
import SwiftTerm
@testable import TmuxCore
@testable import TmuxRender

/// `PaneStateRestorer.modeSequences` is a pure function that doesn't touch tmux and needn't queue in the serialized
/// `IntegrationSuite`, so it is a top-level suite. The regression note for each case is written next to its argument.
@Suite("attach mode-bit synthesis")
struct PaneModeSequenceTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let label: String
        let pane: TmuxPaneInfo
        let contains: [String]
        var excludes: [String] = []
        var testDescription: String { label }
    }

    static func pane(cursorVisible: Bool = true, appCursor: Bool = false,
                     mouse: PaneMouseMode = .off, sgr: Bool = false, wrap: Bool = true,
                     region: ClosedRange<Int> = 0...23) -> TmuxPaneInfo {
        TmuxPaneInfo(
            sessionID: "$0", windowID: "@0", paneID: "%0", index: 0, isActive: true,
            width: 80, height: 24, currentPath: "/tmp", currentCommand: "zsh", title: "",
            cursorX: 3, cursorY: 5, alternateOn: false, wrap: wrap,
            cursorVisible: cursorVisible, insertMode: false,
            applicationCursorKeys: appCursor, applicationKeypad: false, originMode: false,
            scrollRegion: region, savedCursorX: nil, savedCursorY: nil,
            mouseMode: mouse, mouseSGR: sgr,
            left: 0, top: 0, right: 79, bottom: 23)
    }

    @Test("Mode bits → escape sequences", arguments: [
        // // DECTCEM: both directions of cursor visibility must be asserted explicitly.
        Case(label: "cursor hidden", pane: pane(cursorVisible: false), contains: ["\u{1B}[?25l"]),
        Case(label: "cursor visible", pane: pane(cursorVisible: true), contains: ["\u{1B}[?25h"]),
        // // DECCKM: application cursor keys on / off.
        Case(label: "application cursor keys on", pane: pane(appCursor: true), contains: ["\u{1B}[?1h"]),
        Case(label: "application cursor keys off", pane: pane(appCursor: false), contains: ["\u{1B}[?1l"]),
        // // Mouse: all + SGR must both be sent; off must be turned off explicitly, and 1003 must not linger.
        Case(label: "mouse all + SGR", pane: pane(mouse: .all, sgr: true),
             contains: ["\u{1B}[?1003h", "\u{1B}[?1006h"]),
        Case(label: "mouse off", pane: pane(mouse: .off),
             contains: ["\u{1B}[?1000l"], excludes: ["\u{1B}[?1003h"]),
        // // The scroll region DECSTBM is 1-based (2...20 → 3;21); wrap off = DECAWM off.
        Case(label: "scroll region and wrap", pane: pane(wrap: false, region: 2...20),
             contains: ["\u{1B}[3;21r", "\u{1B}[?7l"]),
    ])
    func emitsModeSequences(_ c: Case) {
        let seq = PaneStateRestorer.modeSequences(for: c.pane)
        for s in c.contains { #expect(seq.contains(s), "\(c.label) is missing \(s.debugDescription)") }
        for s in c.excludes { #expect(!seq.contains(s), "\(c.label) should not have \(s.debugDescription)") }
    }
}

/// Content restore of a primary-screen pane (the non-alt-screen branch of `restore`) is guarded cell by cell by
/// `AttachFidelityTests.primaryScreenTUIFidelity`; the former plainPaneRestoresVisibleContent has been removed.
extension IntegrationSuite {
  @Suite("attach state rebuild")
  @MainActor
  struct AttachRestoreTests {
    @Test func alternateScreenPaneRestoresBothBuffers() async throws {
        let harness = try TmuxHarness()
        try harness.makeSession()
        defer { harness.kill() }

        // // Leave recognizable content on the primary screen, then enter the alt-screen and draw something else.
        try harness.cli(["send-keys", "-t", "%0", "-H"] +
                        TmuxEscaping.hexBytes("echo PRIMARY_MARKER"))
        try harness.cli(["send-keys", "-t", "%0", "Enter"])
        try await Task.sleep(for: .milliseconds(600))
        try harness.cli(["send-keys", "-t", "%0", "-H"] +
                        TmuxEscaping.hexBytes("printf '\\033[?1049h\\033[2J\\033[HALT_MARKER'"))
        try harness.cli(["send-keys", "-t", "%0", "Enter"])

        // // Poll the precondition rather than a fixed sleep: when the machine is busy the shell may not finish within 900ms,
        // // and a fixed wait would make this test randomly red in full runs.
        var entered = false
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            if (try harness.cli(["display-message", "-p", "-t", "%0", "#{alternate_on}"]))
                .trimmingCharacters(in: .whitespacesAndNewlines) == "1" { entered = true; break }
        }
        #expect(entered, "pane did not enter the alt-screen within 4 seconds, precondition not met")

        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmuxPath, socketName: harness.socketName,
            sessionName: harness.sessionName, rows: 24, cols: 80))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let snapshot = try await TmuxSnapshot.fetch(using: client)
        let paneInfo = try #require(snapshot.pane("%0"))
        #expect(paneInfo.alternateOn, "precondition not met: pane should be in the alt-screen")

        let session = PaneTerminalSession(paneID: "%0", cols: 80, rows: 24)
        try await PaneStateRestorer.restore(pane: paneInfo, into: session, using: client)

        #expect(session.snapshot.plainText.contains("ALT_MARKER"), "alt-screen content not restored")

        // // After leaving the alt-screen the primary screen must return to its original content — a direct check of the three-stage injection.
        session.feed(Array("\u{1B}[?1049l".utf8))
        #expect(session.snapshot.plainText.contains("PRIMARY_MARKER"), "primary screen content lost after leaving the alt-screen, meaning history wasn't fed into the primary buffer first")
    }
}
}
