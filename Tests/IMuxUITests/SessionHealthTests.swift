import Foundation
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// The sidebar state machine (spec 2026-10-16 §3.3, §5). Clock injected, no sleeping.
@Suite("session state machine")
struct SessionHealthTests {
    private let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    private func pane(_ id: String = "%0", session: String = "$1", command: String,
                      exit: (Int, Int)? = nil, error: Bool = false,
                      alternate: Bool = false) -> TmuxPaneInfo {
        TmuxPaneInfo(sessionID: session, windowID: "@0", paneID: id, index: 0,
                     isActive: true, width: 80, height: 24, currentPath: "/tmp",
                     currentCommand: command, title: "t", cursorX: 0, cursorY: 0,
                     alternateOn: alternate, wrap: true, cursorVisible: true, insertMode: false,
                     applicationCursorKeys: false, applicationKeypad: false, originMode: false,
                     scrollRegion: 0...23, savedCursorX: nil, savedCursorY: nil,
                     mouseMode: .off, mouseSGR: false,
                     left: 0, top: 0, right: 79, bottom: 23,
                     lastExit: exit.map { PaneExit(code: $0.0, epoch: $0.1) },
                     errorVisible: error)
    }

    /// Foreground is `$0`, `$1` is the background session. Feeds snapshots in order and returns `$1`'s summary status.
    private func run(_ steps: [(TimeInterval, [TmuxPaneInfo])], viewing: String? = "$0")
        -> SessionHealth {
        var h = SessionHealth()
        for (dt, panes) in steps { h.observe(panes: panes, viewing: viewing, now: t0 + dt) }
        return h
    }

    private let epoch0 = 1_760_000_000

    // MARK: Exited

    @Test("A long-running program (>= 30 s) returns to the shell with no exit code -> exited")
    func longRunnerExits() {
        let h = run([(0, [pane(command: "ngrok")]), (30, [pane(command: "ngrok")]),
                     (33, [pane(command: "zsh")])])
        #expect(h.status(for: "$1") == .exited(command: "ngrok", at: t0 + 33))
    }

    @Test("Both sides of the 30 s threshold: 1 s short does not mark, exactly 30 s does")
    func thresholdBoundary() {
        let short = run([(0, [pane(command: "node")]), (29, [pane(command: "zsh")])])
        #expect(short.status(for: "$1") == nil)
        let exact = run([(0, [pane(command: "node")]), (30, [pane(command: "zsh")])])
        #expect(exact.status(for: "$1") != nil)
    }

    @Test("A non-zero code reported at the same time -> marked failed rather than exited")
    func nonZeroExitBecomesFailed() {
        let h = run([(0, [pane(command: "node")]), (60, [pane(command: "zsh", exit: (2, epoch0 + 60))])])
        #expect(h.status(for: "$1") == .failed(code: 2, at: Date(timeIntervalSince1970: TimeInterval(epoch0 + 60))))
    }

    @Test("Exit code arrives one snapshot late: non-zero upgrades exited to failed, 0 withdraws exited")
    func lateExitCode() {
        let up = run([(0, [pane(command: "node")]), (60, [pane(command: "zsh")]),
                      (63, [pane(command: "zsh", exit: (1, epoch0 + 61))])])
        if case .failed(let code, _) = up.status(for: "$1") { #expect(code == 1) } else { Issue.record("should be failed") }
        let down = run([(0, [pane(command: "node")]), (60, [pane(command: "zsh")]),
                        (63, [pane(command: "zsh", exit: (0, epoch0 + 61))])])
        #expect(down.status(for: "$1") == nil)
    }

    @Test("Only the immediately following snapshot can withdraw exited: a later 0 exit code does not clear a mark nobody has seen")
    func laterZeroExitDoesNotClearUnseenMark() {
        let h = run([(0, [pane(command: "node")]), (60, [pane(command: "zsh")]),
                     (63, [pane(command: "zsh")]),
                     (66, [pane(command: "zsh", exit: (0, epoch0 + 65))])])
        #expect(h.status(for: "$1") == .exited(command: "node", at: t0 + 60))
    }

    @Test("If the immediately following snapshot is more than two refresh periods late, a 0 exit code does not withdraw either")
    func retractionHasTimeLimit() {
        let h = run([(0, [pane(command: "node")]), (60, [pane(command: "zsh")]),
                     (60 + SessionHealth.retractWindow + 1,
                      [pane(command: "zsh", exit: (0, epoch0 + 100))])])
        #expect(h.status(for: "$1") == .exited(command: "node", at: t0 + 60))
        let within = run([(0, [pane(command: "node")]), (60, [pane(command: "zsh")]),
                          (60 + SessionHealth.retractWindow,
                           [pane(command: "zsh", exit: (0, epoch0 + 100))])])
        #expect(within.status(for: "$1") == nil)
    }

    @Test("After exited, a second long-running program exits: the mark updates to the latest name and time")
    func newerExitUpdatesMark() {
        let h = run([(0, [pane(command: "node")]), (60, [pane(command: "zsh")]),
                     (63, [pane(command: "ngrok")]), (100, [pane(command: "zsh")])])
        #expect(h.status(for: "$1") == .exited(command: "ngrok", at: t0 + 100))
    }

    @Test("A future epoch written by hand by the user does not invalidate the hook; a different code within the same second also counts as a new event")
    func dedupeByInequality() {
        let h = run([(0, [pane(command: "zsh")]),
                     (3, [pane(command: "zsh", exit: (0, 99_999_999_999))]),
                     (6, [pane(command: "zsh", exit: (1, epoch0))])])
        #expect(h.status(for: "$1") == .failed(code: 1, at: Date(timeIntervalSince1970: TimeInterval(epoch0))))
        let same = run([(0, [pane(command: "zsh", exit: (0, epoch0))]),
                        (3, [pane(command: "zsh", exit: (2, epoch0))])])
        #expect(same.status(for: "$1") != nil)
    }

    @Test("Linked windows: the same pane appearing under two sessions is marked independently in each")
    func linkedWindowTrackedPerSession() {
        func both(_ exit: (Int, Int)?) -> [TmuxPaneInfo] {
            [pane("%0", session: "$1", command: "zsh", exit: exit),
             pane("%0", session: "$2", command: "zsh", exit: exit)]
        }
        let h = run([(0, both(nil)), (3, both((1, epoch0)))], viewing: "$0")
        #expect(h.status(for: "$1") != nil)
        #expect(h.status(for: "$2") != nil)
    }

    // MARK: Not marked

    /// A series of snapshots of a background (or viewed) session that has only the one pane `%0`.
    /// The second item of `exit` is seconds relative to `epoch0`: the argument table is in a static context and cannot reach instance properties.
    struct QuietCase: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let steps: [(dt: TimeInterval, command: String, exit: (code: Int, epochOffset: Int)?)]
        var viewing: String? = "$0"
    }

    /// None of these should leave a mark on the sidebar: normal operation, normal termination, pressed by the user,
    /// old events from before the baseline, and the session the user is looking at.
    @Test("Not marked", arguments: [
        QuietCase(testDescription: "An editor exiting is normal operation",
                  steps: [(0, "vim", nil), (120, "zsh", nil)]),
        QuietCase(testDescription: "Always an idle shell",
                  steps: [(0, "zsh", nil), (100, "zsh", nil)]),
        QuietCase(testDescription: "A long-running program returns to the shell with exit code 0 reported at the same time = normal termination",
                  steps: [(0, "node", nil), (60, "zsh", (0, 60))]),
        QuietCase(testDescription: "130 (Ctrl-C) is pressed by the user, not a failure",
                  steps: [(0, "zsh", nil), (3, "zsh", (130, 0))]),
        QuietCase(testDescription: "148 (Ctrl-Z) is pressed by the user, not a failure",
                  steps: [(0, "zsh", nil), (3, "zsh", (148, 0))]),
        QuietCase(testDescription: "The first snapshot seen only builds the baseline: an existing old exit code does not trigger",
                  steps: [(0, "zsh", (1, 0))]),
        QuietCase(testDescription: "The session being viewed is not marked",
                  steps: [(0, "zsh", nil), (3, "zsh", (1, 0))], viewing: "$1"),
    ])
    func quietCasesStayUnmarked(_ c: QuietCase) {
        let h = run(c.steps.map { step in
            (step.dt, [pane(command: step.command,
                            exit: step.exit.map { ($0.code, epoch0 + $0.epochOffset) })])
        }, viewing: c.viewing)
        #expect(h.status(for: "$1") == nil)
    }

    // MARK: Failed

    @Test("An unchanged timestamp does not retrigger: after clearing, the same exit code does not come back")
    func sameTimestampDoesNotRetrigger() {
        var h = SessionHealth()
        h.observe(panes: [pane(command: "zsh")], viewing: "$0", now: t0)
        h.observe(panes: [pane(command: "zsh", exit: (1, epoch0))], viewing: "$0", now: t0 + 3)
        #expect(h.status(for: "$1") != nil)
        h.markViewing("$1")
        #expect(h.status(for: "$1") == nil)
        h.observe(panes: [pane(command: "zsh", exit: (1, epoch0))], viewing: "$0", now: t0 + 6)
        #expect(h.status(for: "$1") == nil)
    }

    // MARK: Viewing / clearing / summary

    @Test("After switching to it (becoming viewing) the mark is cleared")
    func viewingClears() {
        var h = SessionHealth()
        h.observe(panes: [pane(command: "zsh")], viewing: "$0", now: t0)
        h.observe(panes: [pane(command: "zsh", exit: (1, epoch0))], viewing: "$0", now: t0 + 3)
        #expect(h.status(for: "$1") != nil)
        h.observe(panes: [pane(command: "zsh", exit: (1, epoch0))], viewing: "$1", now: t0 + 6)
        #expect(h.status(for: "$1") == nil)
    }

    @Test("Summary: failed takes priority over exited")
    func failedOutranksExited() {
        let a = { (c: String, exit: (Int, Int)?) in self.pane("%0", command: c, exit: exit) }
        let b = { (c: String, exit: (Int, Int)?) in self.pane("%1", command: c, exit: exit) }
        let h = run([(0, [a("ngrok", nil), b("zsh", nil)]),
                     (40, [a("zsh", nil), b("zsh", (3, epoch0 + 40))])])
        if case .failed(let code, _) = h.status(for: "$1") { #expect(code == 3) } else { Issue.record("should be failed") }
    }

    @Test("Records are dropped after the pane disappears")
    func vanishedPaneDropped() {
        var h = SessionHealth()
        h.observe(panes: [pane(command: "zsh")], viewing: "$0", now: t0)
        h.observe(panes: [pane(command: "zsh", exit: (1, epoch0))], viewing: "$0", now: t0 + 3)
        h.observe(panes: [], viewing: "$0", now: t0 + 6)
        #expect(h.status(for: "$1") == nil)
    }

    // MARK: Error while running

    @Test("An error line appears in the visible area of a running program -> error while running")
    func errorOutputWhileRunning() {
        let h = run([(0, [pane(command: "node")]), (3, [pane(command: "node", error: true)])])
        #expect(h.status(for: "$1") == .errorOutput(command: "node", at: t0 + 3))
    }

    @Test("An error already on screen the first time it is seen: only the baseline is built, not marked")
    func errorOnFirstSightIsBaseline() {
        let h = run([(0, [pane(command: "node", error: true)]), (3, [pane(command: "node", error: true)])])
        #expect(h.status(for: "$1") == nil)
    }

    @Test("After being seen, an error that stays on screen is not re-marked; it is re-marked when scrolled away and reappears")
    func errorStillOnScreenAfterViewing() {
        var h = SessionHealth()
        h.observe(panes: [pane(command: "node")], viewing: "$0", now: t0)
        h.observe(panes: [pane(command: "node", error: true)], viewing: "$0", now: t0 + 3)
        h.observe(panes: [pane(command: "node", error: true)], viewing: "$1", now: t0 + 6)
        h.observe(panes: [pane(command: "node", error: true)], viewing: "$0", now: t0 + 9)
        #expect(h.status(for: "$1") == nil)
        h.observe(panes: [pane(command: "node")], viewing: "$0", now: t0 + 12)
        h.observe(panes: [pane(command: "node", error: true)], viewing: "$0", now: t0 + 15)
        #expect(h.status(for: "$1") == .errorOutput(command: "node", at: t0 + 15))
    }

    @Test("Errors on screen of an idle shell, editor, or alternate-screen program do not count", arguments: [
        ("zsh", false), ("vim", false), ("less", true),
    ])
    func errorIgnoredOutsideRunningMainScreen(command: String, alternate: Bool) {
        let h = run([(0, [pane(command: command, alternate: alternate)]),
                     (3, [pane(command: command, error: true, alternate: alternate)])])
        #expect(h.status(for: "$1") == nil)
    }

    @Test("After an error while running, the program exits: exited / failed overrides it")
    func exitOverridesErrorOutput() {
        let exited = run([(0, [pane(command: "node")]), (30, [pane(command: "node", error: true)]),
                          (33, [pane(command: "zsh", error: true)])])
        #expect(exited.status(for: "$1") == .exited(command: "node", at: t0 + 33))
        let failed = run([(0, [pane(command: "node")]), (3, [pane(command: "node", error: true)]),
                          (6, [pane(command: "zsh", exit: (1, epoch0 + 5), error: true)])])
        #expect(failed.status(for: "$1") == .failed(code: 1, at: Date(timeIntervalSince1970: TimeInterval(epoch0 + 5))))
    }

    @Test("Summary: exited takes priority over another pane's error while running")
    func exitedOutranksErrorOutput() {
        let h = run([(0, [pane("%0", command: "ngrok"), pane("%1", command: "node")]),
                     (30, [pane("%0", command: "ngrok"), pane("%1", command: "node")]),
                     (33, [pane("%0", command: "zsh"), pane("%1", command: "node", error: true)])])
        #expect(h.status(for: "$1") == .exited(command: "ngrok", at: t0 + 33))
    }

    // MARK: A new error while an old one is still on screen (capture-pane counts line numbers)

    /// The node in `$1` already has an error on screen and its mark has been seen and cleared; returns the state machine at that point.
    private func seenOneError() -> SessionHealth {
        var h = run([(0, [pane(command: "node")]), (3, [pane(command: "node", error: true)])])
        h.markViewing("$1")
        return h
    }

    @Test("Another error arrives below (absolute line number grows) -> error while running; the first scan only builds the baseline")
    func newErrorBelowOldOne() {
        var h = seenOneError()
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 0, rows: [5], viewing: "$0", now: t0 + 6)
        #expect(h.status(for: "$1") == nil)
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 0, rows: [5, 8], viewing: "$0", now: t0 + 9)
        #expect(h.status(for: "$1") == .errorOutput(command: "node", at: t0 + 9))
    }

    @Test("Output scrolls: the same error's line number shrinks, history grows, absolute line number unchanged -> not marked")
    func scrollingIsNotNewError() {
        var h = seenOneError()
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 0, rows: [5], viewing: "$0", now: t0 + 6)
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 3, rows: [2], viewing: "$0", now: t0 + 9)
        #expect(h.status(for: "$1") == nil)
    }

    @Test("History shrinks (clear-history) -> baseline rebuilt, not marked")
    func historyShrinkRebaselines() {
        var h = seenOneError()
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 100, rows: [5], viewing: "$0", now: t0 + 6)
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 0, rows: [7], viewing: "$0", now: t0 + 9)
        #expect(h.status(for: "$1") == nil)
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 0, rows: [7, 9], viewing: "$0", now: t0 + 12)
        #expect(h.status(for: "$1") != nil)
    }

    @Test("A new error appearing while viewing only enters the baseline: no catch-up mark after switching away")
    func newErrorWhileViewingOnlyRebaselines() {
        var h = seenOneError()
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 0, rows: [5], viewing: "$1", now: t0 + 6)
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 0, rows: [5, 8], viewing: "$1", now: t0 + 9)
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 0, rows: [5, 8], viewing: "$0", now: t0 + 12)
        #expect(h.status(for: "$1") == nil)
    }

    @Test("After all errors scroll off screen the baseline is void: reappearing goes through \"none -> some\", and the scan only builds the baseline")
    func baselineDroppedWhenErrorsLeaveScreen() {
        var h = seenOneError()
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 0, rows: [5], viewing: "$0", now: t0 + 6)
        h.observe(panes: [pane(command: "node")], viewing: "$0", now: t0 + 9)
        h.observe(panes: [pane(command: "node", error: true)], viewing: "$0", now: t0 + 12)
        h.markViewing("$1")
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 0, rows: [9], viewing: "$0", now: t0 + 15)
        #expect(h.status(for: "$1") == nil)
    }

    @Test("A new error does not downgrade \"failed\"")
    func newErrorKeepsFailed() {
        var h = run([(0, [pane(command: "node")]), (3, [pane(command: "node", exit: (1, epoch0 + 2), error: true)])])
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 0, rows: [5], viewing: "$0", now: t0 + 6)
        h.observeErrorLines(sessionID: "$1", paneID: "%0", history: 0, rows: [5, 8], viewing: "$0", now: t0 + 9)
        #expect(h.status(for: "$1") == .failed(code: 1, at: Date(timeIntervalSince1970: TimeInterval(epoch0 + 2))))
    }

    @Test("Hover tooltip wording")
    func tooltips() {
        let failed = SessionStatus.failed(code: 1, at: t0).tooltip
        #expect(failed.hasPrefix("The last command failed (exit code 1), "))
        #expect(SessionStatus.exited(command: "ngrok", at: t0).tooltip.hasPrefix("ngrok exited, "))
        #expect(SessionStatus.errorOutput(command: "node", at: t0).tooltip.hasPrefix("node printed an error, "))
    }
}
