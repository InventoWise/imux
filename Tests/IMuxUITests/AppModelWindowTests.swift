import Foundation
import Testing
@testable import IMuxUI
@testable import TmuxCore

@Suite("AppModel window dimension")
@MainActor
struct AppModelWindowTests {
    private func snapshot(sessions: [(String, String)],
                          windows: [(String, String, Int, String, Bool)],
                          panes: [(String, String, String, Bool)],
                          sequence: UInt64 = 0) -> TmuxSnapshot {
        TmuxSnapshot(
            sessions: sessions.map {
                TmuxSessionInfo(sessionID: $0.0, name: $0.1, attachedClients: 0, activity: 0)
            },
            windows: windows.map {
                TmuxWindowInfo(sessionID: $0.0, windowID: $0.1, index: $0.2,
                               name: $0.3, isActive: $0.4, layout: "")
            },
            panes: panes.map {
                TmuxPaneInfo(sessionID: $0.0, windowID: $0.1, paneID: $0.2, index: 0,
                             isActive: $0.3, width: 80, height: 24, currentPath: "",
                             currentCommand: "zsh", title: "", cursorX: 0, cursorY: 0,
                             alternateOn: false, wrap: true, cursorVisible: true,
                             insertMode: false, applicationCursorKeys: false,
                             applicationKeypad: false, originMode: false,
                             scrollRegion: 0...23, savedCursorX: nil, savedCursorY: nil,
                             mouseMode: .off, mouseSGR: false,
                             left: 0, top: 0, right: 79, bottom: 23)
            },
            sequence: sequence)
    }

    /// A regressing snapshot must be dropped.
    ///
    /// A snapshot has two producers (the direct pull in `refreshSnapshot()` and the reconciler's buffered loop),
    /// with no ordering guarantee between them. At T2 `apply()` only changed the model, so applying an old state was invisible;
    /// T4 made it drive the episode (reconciliation), so an old snapshot would pull `visiblePaneID` back one step →
    /// one episode switch → the next snapshot switches back: two full-screen captures plus one visible flicker.
    @Test("regressing snapshot is discarded")
    func staleSnapshotIsDiscarded() {
        let model = AppModel()
        model.apply(snapshot(
            sessions: [("$1", "dev")],
            windows: [("$1", "@1", 0, "a", true), ("$1", "@2", 1, "b", false)],
            panes: [("$1", "@1", "%1", true), ("$1", "@2", "%2", true)],
            sequence: 20))
        model.select(windowID: "@2")

        // The older one (when @2 did not exist yet) arrives late.
        model.apply(snapshot(
            sessions: [("$1", "dev")],
            windows: [("$1", "@1", 0, "a", true)],
            panes: [("$1", "@1", "%1", true)],
            sequence: 10))

        #expect(model.tabs(in: "$1").count == 2, "the old snapshot was applied, the tab bar lost one tab")
        #expect(model.selectedWindowID == "@2", "the selection was moved by the old snapshot's fallback rule")
        #expect(model.visiblePaneID == "%2", "visiblePaneID went back to the old value — reconciliation would switch episode because of it")
    }

    /// Rule 1: first entering a session → select its active window.
    @Test("first apply selects the active window")
    func firstApplySelectsActiveWindow() {
        let model = AppModel()
        model.apply(snapshot(
            sessions: [("$1", "dev")],
            windows: [("$1", "@1", 0, "editor", false), ("$1", "@2", 1, "server", true)],
            panes: [("$1", "@1", "%1", true), ("$1", "@2", "%2", true)]))
        #expect(model.selectedWindowID == "@2")
        #expect(model.visiblePaneID == "%2")
    }

    /// Rule 2: the selected window is killed externally → fall back to that session's active window.
    @Test("falls back after the selected window disappears")
    func fallsBackWhenSelectedWindowVanishes() {
        let model = AppModel()
        model.apply(snapshot(
            sessions: [("$1", "dev")],
            windows: [("$1", "@1", 0, "a", true), ("$1", "@2", 1, "b", false)],
            panes: [("$1", "@1", "%1", true), ("$1", "@2", "%2", true)]))
        model.select(windowID: "@2")
        model.apply(snapshot(
            sessions: [("$1", "dev")],
            windows: [("$1", "@1", 0, "a", true)],
            panes: [("$1", "@1", "%1", true)]))
        #expect(model.selectedWindowID == "@1", "should fall back to the active window after an external kill")
    }

    /// Rule 3: an external rename does not move the selection.
    @Test("rename does not change the selection")
    func renameKeepsSelection() {
        let model = AppModel()
        model.apply(snapshot(
            sessions: [("$1", "dev")],
            windows: [("$1", "@1", 0, "old", true), ("$1", "@2", 1, "b", false)],
            panes: [("$1", "@1", "%1", true), ("$1", "@2", "%2", true)]))
        model.select(windowID: "@2")
        model.apply(snapshot(
            sessions: [("$1", "dev")],
            windows: [("$1", "@1", 0, "renamed", true), ("$1", "@2", 1, "b", false)],
            panes: [("$1", "@1", "%1", true), ("$1", "@2", "%2", true)]))
        #expect(model.selectedWindowID == "@2")
    }

    /// Switching session: the selection follows to the new session's active window.
    @Test("after switching session the new session's active window is selected")
    func switchingSessionResetsWindowSelection() {
        let model = AppModel()
        model.apply(snapshot(
            sessions: [("$1", "a"), ("$2", "b")],
            windows: [("$1", "@1", 0, "w1", true), ("$2", "@9", 0, "w9", true)],
            panes: [("$1", "@1", "%1", true), ("$2", "@9", "%9", true)]))
        #expect(model.selectedWindowID == "@1")
        model.select(sessionID: "$2")
        model.apply(model.snapshot!)          // replay the same snapshot to trigger the rules
        #expect(model.selectedWindowID == "@9")
    }

    /// The selection is a **(session, window) pair**: writing only the window half makes `apply()` validate it against
    /// a `selectedSessionID` left elsewhere, decide "this window is not in this session",
    /// and then move the selection to that session's active window by the fallback rule —
    /// the sidebar highlights B while the terminal shows A, and this replays on every snapshot.
    @Test("select(windowID:) writes the session too, so apply() no longer moves the selection")
    func selectingWindowCarriesItsSession() {
        let model = AppModel()
        model.apply(snapshot(
            sessions: [("$1", "a"), ("$2", "b")],
            windows: [("$1", "@1", 0, "w1", true), ("$1", "@2", 1, "w2", false),
                      ("$2", "@9", 0, "w9", true)],
            panes: [("$1", "@1", "%1", true), ("$1", "@2", "%2", true),
                    ("$2", "@9", "%9", true)]))
        // Simulate the session switch that the generation guard blocked: it only managed to write the session half.
        model.select(sessionID: "$2")
        model.select(windowID: "@2")           // the user clicked the second tab of $1
        #expect(model.selectedSessionID == "$1", "the window's owning session was not carried along")

        model.apply(model.snapshot!)           // any apply from the reconciler
        #expect(model.selectedWindowID == "@2", "the selection was moved to another session's active window")
        #expect(model.visiblePaneID == "%2")
    }

    @Test("tabs sorted by index")
    func tabsAreSortedByIndex() {
        let model = AppModel()
        model.apply(snapshot(
            sessions: [("$1", "dev")],
            windows: [("$1", "@2", 2, "c", false), ("$1", "@1", 0, "a", true),
                      ("$1", "@3", 1, "b", false)],
            panes: [("$1", "@1", "%1", true)]))
        #expect(model.tabs(in: "$1").map(\.windowID) == ["@1", "@3", "@2"])
    }

    // MARK: - notice (feedback for failed window operations, minimal T4 version)

    /// Clears itself on expiry. The duration is injectable (the brief explicitly allows it): the default 5 seconds is for production,
    /// the unit test uses a short interval for speed instead of really waiting 5 seconds.
    /// The arrival assertion polls (existing convention in this project): the moment the timer is actually scheduled is not guaranteed.
    @Test("clears itself after expiry")
    func noticeClearsAfterDuration() async throws {
        let model = AppModel(noticeDuration: .milliseconds(80))
        model.setNotice("failed")
        try #require(model.notice == "failed", "Precondition: should be readable immediately after setting")

        var cleared = false
        for _ in 0..<50 {
            if model.notice == nil { cleared = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(cleared, "notice should be cleared automatically after the set duration, got \(String(describing: model.notice))")
    }

    /// Setting repeatedly resets the timer; the old timer left by the previous one must not clear it early.
    ///
    /// This test uncovered a real race, not just a bad timing assumption in the test itself:
    /// there is a real window between `Task.cancel()` and `Task.sleep` — if the old timer's
    /// duration has already expired in **real time** (even just "the wake-up continuation is already queued on
    /// the MainActor and has not run yet"), `cancel()` cannot catch up, `Task.sleep`
    /// returns normally instead of throwing, and the old closure runs to the end and clears the newly set message.
    /// Reproduced when this machine was shared with other concurrently running Claude sessions: a 1-second timer
    /// measured 2.6+ seconds from creation to actually being scheduled. `AppModel.setNotice`
    /// now has a `noticeGeneration` that increments on every call as a backstop (the same
    /// pattern as `connectionEpoch`/`selectionGeneration` in `IMuxSession.swift`): whether the old closure exits early because it was
    /// cancelled or returns normally after hitting this window, it must check the generation before writing
    /// `notice = nil`, and do nothing if it is not the current one.
    ///
    /// The assertion measures **"how long from the reset moment to the actual clearing"**, with no fixed checkpoint:
    /// `Task.sleep` can only be late, never early — when the reset takes effect this duration is necessarily
    /// >= `noticeDuration` (scheduling delay only makes it later); this is a mathematical guarantee,
    /// so with a correct reset this test cannot fail falsely because of scheduling delay.
    ///
    /// The discriminating bandwidth (the gap between the threshold and the theoretical time of "no effect") depends on `S1` (the wait
    /// before the reset) itself — the threshold is pinned near `duration`, the "no effect" signal lands near
    /// `duration - S1`, and the gap is roughly `S1`. The first version had `S1=400ms`, giving only
    /// about 400ms of bandwidth, while on this machine (shared with other concurrently running Claude sessions) scheduling
    /// delay was measured at 2.6+ seconds — not enough bandwidth, the "no effect" signal would be padded past the threshold by the delay,
    /// a false green (safe direction: it only misses a really broken implementation, never flags a healthy one).
    /// Now `S1=4000ms`, bandwidth about 3900ms, more than 50% above the worst measured delay
    /// of margin. This is the only gate pinning the "reset the timer" semantics — see the file-header analysis; the current
    /// implementation relies on `try? await Task.sleep` (not `catch { return }`) + the generation guard,
    /// when cancel cannot catch up with expiry the old closure runs to the end anyway, and `noticeGeneration` is the only
    /// implementation of that semantics, worth spending a few seconds of test time on its discriminating power.
    @Test("repeated set resets the timer, not cleared early by the previous one's old timer")
    func settingAgainResetsTheClock() async throws {
        let duration = Duration.milliseconds(5000)
        let model = AppModel(noticeDuration: duration)
        model.setNotice("first")
        try await Task.sleep(for: .milliseconds(4000))   // clearly shorter than 5000ms, the old timer has not expired yet

        let resetPoint = ContinuousClock.now
        model.setNotice("second")
        #expect(model.notice == "second", "The new value should be readable immediately at the reset moment")

        // The arrival assertion polls (existing convention in this project), with a generous budget — scheduling delay only affects
        // how long we wait, not the "how long it took" measured below.
        var cleared = false
        for _ in 0..<500 {
            if model.notice == nil { cleared = true; break }
            try await Task.sleep(for: .milliseconds(30))
        }
        try #require(cleared, "waited 15 seconds and notice still has not cleared itself")

        let elapsed = ContinuousClock.now - resetPoint
        #expect(elapsed >= .milliseconds(4900),
                "Cleared too early (\(elapsed)), looks like the old timer from before the reset cleared it, not the new timer after the reset")
    }
}
