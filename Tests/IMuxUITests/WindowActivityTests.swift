import Foundation
import Observation
import Testing
@testable import IMuxUI
@testable import TmuxCore

@Suite("tab activity mark")
@MainActor
struct WindowActivityTests {
    /// Two windows: @0 has two panes %0/%1 (split), @1 has %2.
    private func snapshot(windows: [String] = ["@0", "@1"]) -> TmuxSnapshot {
        var w: [TmuxWindowInfo] = []
        var p: [TmuxPaneInfo] = []
        func pane(_ pid: String, _ wid: String) -> TmuxPaneInfo {
            TmuxPaneInfo(
                sessionID: "$0", windowID: wid, paneID: pid, index: 0, isActive: true,
                width: 80, height: 24, currentPath: "/tmp", currentCommand: "zsh", title: "",
                cursorX: 0, cursorY: 0, alternateOn: false, wrap: true, cursorVisible: true,
                insertMode: false, applicationCursorKeys: false, applicationKeypad: false,
                originMode: false, scrollRegion: 0...23, savedCursorX: nil, savedCursorY: nil,
                mouseMode: .off, mouseSGR: false,
                left: 0, top: 0, right: 79, bottom: 23)
        }
        for (index, wid) in windows.enumerated() {
            w.append(TmuxWindowInfo(sessionID: "$0", windowID: wid, index: index,
                                    name: "w\(index)", isActive: index == 0, layout: ""))
        }
        if windows.contains("@0") { p += [pane("%0", "@0"), pane("%1", "@0")] }
        if windows.contains("@1") { p += [pane("%2", "@1")] }
        return TmuxSnapshot(sessions: [], windows: w, panes: p)
    }

    private func makeActivity() -> WindowActivity {
        let activity = WindowActivity()
        activity.noteSnapshot(snapshot())
        return activity
    }

    /// This is the key to whether the badge is usable: the tab the user is staring at keeps producing output,
    /// and if it were marked too it would stay lit forever, making the badge pointless on the spot.
    @Test("The window being viewed is never marked")
    func viewedWindowIsNeverMarked() {
        let activity = makeActivity()
        activity.markViewing("@0")

        activity.noteOutput(pane: "%0")
        activity.noteOutput(pane: "%1")   // another pane of the same window (split)

        #expect(activity.unseen.isEmpty, "got \(activity.unseen)")
    }

    @Test("Split: output from any pane of the same window counts as that window's")
    func anyPaneInWindowCounts() {
        let activity = makeActivity()
        activity.markViewing("@1")

        activity.noteOutput(pane: "%1")   // the second pane of @0

        #expect(activity.hasUnseen("@0"))
    }

    @Test("Switching to it to look clears it")
    func viewingClearsTheMark() {
        let activity = makeActivity()
        activity.markViewing("@0")
        activity.noteOutput(pane: "%2")
        #expect(activity.hasUnseen("@1"))

        activity.markViewing("@1")

        #expect(!activity.hasUnseen("@1"))
    }

    /// After switching away the original window becomes "markable" again.
    @Test("After switching away the original window can be marked again")
    func previouslyViewedWindowCanBeMarkedAgain() {
        let activity = makeActivity()
        activity.markViewing("@0")
        activity.markViewing("@1")

        activity.noteOutput(pane: "%0")

        #expect(activity.hasUnseen("@0"))
    }

    @Test("An unknown pane is simply ignored")
    func unknownPaneIsIgnored() {
        let activity = makeActivity()
        activity.markViewing("@0")
        activity.noteOutput(pane: "%99")
        #expect(activity.unseen.isEmpty)
    }

    /// The lifetime of the set is the whole connection, not one episode: without pruning it would grow without bound as
    /// windows are added and removed.
    @Test("When a window is gone it is pruned from the set")
    func deadWindowsArePruned() {
        let activity = makeActivity()
        activity.markViewing("@0")
        activity.noteOutput(pane: "%2")
        #expect(activity.hasUnseen("@1"))

        activity.noteSnapshot(snapshot(windows: ["@0"]))   // @1 was killed

        #expect(activity.unseen.isEmpty, "got \(activity.unseen)")
    }

    /// In a new connection the window ids are numbered from @0 again, and keeping old marks would be a batch of wrong entries that happen to match.
    @Test("reset clears everything")
    func resetClearsEverything() {
        let activity = makeActivity()
        activity.markViewing("@0")
        activity.noteOutput(pane: "%2")

        activity.reset()

        #expect(activity.unseen.isEmpty)
        #expect(activity.viewing == nil)
        // The index must be cleared too: otherwise after reset output from an old pane would still mark the old window
        activity.noteOutput(pane: "%2")
        #expect(activity.unseen.isEmpty, "reset did not clear the pane->window index")
    }

    /// `@Observable` notifies even when assigned the same value (measured on Swift 6.2.4). A background pane does an
    /// `insert` for every piece of output, thousands of notifications per second under a flood, with the tab strip and sidebar recomputing along. Ones already marked are not written again.
    @Test("Repeated output, an identical snapshot, and an identical viewing do not trigger observation notifications")
    func repeatedNoOpUpdatesDoNotNotify() {
        let activity = makeActivity()
        activity.markViewing("@0")
        activity.noteOutput(pane: "%2")
        try? #require(activity.hasUnseen("@1"))

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func hit() { lock.withLock { count += 1 } }
            var fired: Int { lock.withLock { count } }
        }
        let box = Box()
        func watch(_ body: () -> Void) {
            withObservationTracking {
                _ = activity.unseen
                _ = activity.viewing
            } onChange: { box.hit() }
            body()
        }
        watch { activity.noteOutput(pane: "%2") }
        watch { activity.noteSnapshot(snapshot()) }
        watch { activity.markViewing("@0") }
        #expect(box.fired == 0, "an update with no change triggered \(box.fired) notifications")
    }
}
