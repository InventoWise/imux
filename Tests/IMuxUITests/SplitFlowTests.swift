import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// End-to-end for splitting: real tmux -> IMuxSession -> a group of PaneControllers -> their renderers.
///
/// Why this suite exists: after T2 all 296 tests were green, but **none** of them ran the path with
/// two panes online at once; all green only says the single-pane case was not broken. Whether splitting works,
/// the only criterion is "the two panes each receive their own bytes, with no cross-talk".
@Suite("Split flow (§50)", .serialized, .tmux(.session))
@MainActor
struct SplitFlowTests {
    final class RecordingSink: TerminalSink {
        var fed: [UInt8] = []
        func feed(_ bytes: [UInt8]) { fed.append(contentsOf: bytes) }
        func resize(cols: Int, rows: Int) {}
        var text: String { String(decoding: fed, as: UTF8.self) }
    }

    private struct Harness {
        let socket: String
        let tmux: String

        init() throws {
            socket = "imux-ui-\(UUID().uuidString.prefix(8))"
            tmux = try TmuxDiscovery.find().path
        }

        @discardableResult
        func cli(_ args: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmux)
            process.arguments = ["-L", socket] + args
            let out = Pipe()
            let err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw Failure.command(args: args, status: process.terminationStatus,
                                      stderr: String(decoding: errData, as: UTF8.self)
                                          .trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return String(decoding: outData, as: UTF8.self)
        }

        enum Failure: Error, CustomStringConvertible {
            case command(args: [String], status: Int32, stderr: String)
            var description: String {
                guard case .command(let args, let status, let stderr) = self else { return "" }
                return "tmux \(args.joined(separator: " ")) exit code \(status): \(stderr)"
            }
        }

        /// Teardown goes by the **process table**, not by what tmux says.
        ///
        /// The old implementation only sent `kill-server`, then judged alive/dead by whether the `list-sessions` output contains `$`.
        /// Neither holds: a `-CC` client that is still attached survives `kill-server`,
        /// and a live server with no sessions answers "exit code 0 + empty output", which would be read as
        /// dead, so teardown deleted the socket file and left, orphaning both processes permanently.
        /// For the full chain of evidence see `TmuxSocketReaper`.
        func kill() {
            let survivors = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux)
            if !survivors.isEmpty {
                FileHandle.standardError.write(Data(
                    "[SplitFlowTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }
    }

    private func started(_ harness: Harness, sink: RecordingSink) async throws -> IMuxSession {
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: sink)
        try await session.start()
        let first = try #require(session.model.sessions.first)
        try await session.select(sessionID: first.sessionID)
        return session
    }

    /// Waits for the pane count in the group to settle. Reconciliation is driven by `%layout-change` and is asynchronous.
    private func waitForPanes(_ session: IMuxSession, count: Int) async throws {
        for _ in 0..<60 where session.paneGroup.paneIDs.count != count {
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The criterion is "each receives its own, no cross-talk", not "bytes arrived": a single pane could satisfy the latter.
    ///
    /// It also guards focus (formerly `ownSplitFocusesTheNewPane`, now merged in): a split we initiate hands
    /// focus to the new pane (tmux also makes it active, so the two agree). It forms a **pair** with
    /// "an external split does not steal focus" in `externalSplitIsPickedUpWithoutNewEpisode`:
    /// looking at this half alone, a wrong implementation that "always follows tmux's active pane" would also pass.
    @Test("After a split focus lands on the new pane, and the two panes each render their own output")
    func splitProducesTwoIndependentPanes() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "120", "-y", "40"])

        let leftSink = RecordingSink()
        let session = try await started(harness, sink: leftSink)
        defer { session.invalidate(); Task { await session.shutdown() } }
        try #require(session.paneGroup.paneIDs.count == 1)
        let left = try #require(session.paneGroup.paneIDs.first)
        // The pane that stays **must not change controller**: re-check this after the split.
        let leftController = try #require(session.paneGroup.controller(for: left))

        await session.splitPane(left, .right)

        // `splitPane` runs syncGroup and focus synchronously: the user clicked split,
        // so the cursor should be in the new pane right then, not wait for a reconciliation round. Hence no polling here.
        #expect(session.paneGroup.paneIDs.count == 2,
                "when splitPane returned the group did not yet have the new pane, got \(session.paneGroup.paneIDs)")
        let created = session.paneGroup.paneIDs.first { $0 != left }
        #expect(created != nil && session.paneGroup.focusedPaneID == created,
                "after the split focus did not follow to the new pane, got \(String(describing: session.paneGroup.focusedPaneID))")

        try await waitForPanes(session, count: 2)
        try #require(session.paneGroup.paneIDs.count == 2,
                     "reconciliation did not bring the new pane into the group within 6 seconds, got \(session.paneGroup.paneIDs)")

        #expect(session.paneGroup.controller(for: left) === leftController, """
            The split swapped the remaining pane to a new controller: that amounts to a RIS + full-screen rebuild, \
            and the layout changes on every drag step
            """)

        // The new pane's sink is handed over by the view (we do it on its behalf in headless); binding triggers its own rebuild.
        let right = try #require(session.paneGroup.paneIDs.first { $0 != left })
        let rightSink = RecordingSink()
        session.paneGroup.controller(for: right)?.bind(sink: rightSink)

        try harness.cli(["send-keys", "-t", left, "echo MARK_LEFT", "Enter"])
        try harness.cli(["send-keys", "-t", right, "echo MARK_RIGHT", "Enter"])

        for _ in 0..<60 where !(leftSink.text.contains("MARK_LEFT")
                                && rightSink.text.contains("MARK_RIGHT")) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(leftSink.text.contains("MARK_LEFT"), "the left pane did not receive its own output")
        #expect(rightSink.text.contains("MARK_RIGHT"), """
            The right pane did not receive its own output: most likely `-A on` was not sent for the new pane, \
            or its rebuild did not run (feedOpen stayed closed)
            """)
        #expect(!leftSink.text.contains("MARK_RIGHT"), "the left pane got the right pane's output mixed in")
        #expect(!rightSink.text.contains("MARK_LEFT"), "the right pane got the left pane's output mixed in")

        // The geometry must be right too: a vertical split, both share the same top edge and have different left edges.
        let grid = session.paneGroup.grid
        let leftRect = try #require(grid.rect(left))
        let rightRect = try #require(grid.rect(right))
        #expect(leftRect.top == rightRect.top)
        #expect(rightRect.left == leftRect.right + 2, """
            The two panes are not separated by exactly 1 divider cell: left R=\(leftRect.right), right L=\(rightRect.left)
            """)
        #expect(session.paneGroup.grid.dividers().count == 1)
    }

    /// An external client (here the CLI) splits, and we must follow automatically: `%layout-change`
    /// is a structural event, takes the incremental branch of reconciliation, and **does not change the episode**.
    ///
    /// Local focus **must stay put** (§58.1 D1: viewing is not selecting; formerly `externalSplitDoesNotStealFocus`,
    /// now merged in): tmux makes the new pane active, and following it would let someone else steal our cursor.
    @Test("An external split is picked up by reconciliation, without a new episode and without stealing local focus")
    func externalSplitIsPickedUpWithoutNewEpisode() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "120", "-y", "40"])

        let sink = RecordingSink()
        let session = try await started(harness, sink: sink)
        defer { session.invalidate(); Task { await session.shutdown() } }
        let left = try #require(session.paneGroup.paneIDs.first)
        try #require(session.paneGroup.focusedPaneID == left)
        let group = session.paneGroup
        let generation = session.selectionGeneration

        try harness.cli(["split-window", "-v", "-t", left])
        try await waitForPanes(session, count: 2)

        #expect(session.paneGroup.paneIDs.count == 2,
                "the external split was not picked up, got \(session.paneGroup.paneIDs)")
        #expect(session.paneGroup === group, "a change within the same window must not replace the whole group")
        #expect(session.selectionGeneration == generation,
                "a change within the same window must not go through select: that would rebuild the whole group")
        #expect(session.paneGroup.focusedPaneID == left, """
            The external split stole local focus: the active pane on the tmux side is already the new one, \
            but the GUI focus is purely local state and must not follow
            """)
    }

    /// After switching away and back, **both** panes are still alive.
    ///
    /// This one was forced out by mutation testing. The "after a split each receives its own" test above looks like it covers the subscription,
    /// but it does not: delete the whole `-A on` that `syncGroup` sends for the new pane and it is still all green
    /// because a newly created pane is streaming by default and was never turned off, so that command is an idempotent no-op.
    ///
    /// What `-A on` really bears load on is this path: when switching away the M8 sweep turns off the stream of every pane of this window,
    /// and switching back must turn them on one by one. If one is not sent, that pane's terminal stays forever on the screen from
    /// the capture rebuild: **the picture is still there, it just never moves again**, the hardest kind to attribute.
    @Test("After switching away and back, both panes still receive output")
    func bothPanesResumeAfterSwitchingAway() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "120", "-y", "40"])
        try harness.cli(["split-window", "-h", "-t", "%0"])
        try harness.cli(["new-window", "-a", "-t", "uitest:{end}"])

        let sink = RecordingSink()
        let session = try await started(harness, sink: sink)
        defer { session.invalidate(); Task { await session.shutdown() } }
        let sid = try #require(session.model.selectedSessionID)
        let tabs = session.model.tabs(in: sid)
        try #require(tabs.count == 2)
        try await session.select(windowID: tabs[0].windowID)
        try #require(session.paneGroup.paneIDs.count == 2,
                     "precondition failed, got \(session.paneGroup.paneIDs)")

        // Switch away: the M8 sweep turns off the stream of both panes of this window.
        try await session.select(windowID: tabs[1].windowID)
        // Switch back: both must be turned on again.
        try await session.select(windowID: tabs[0].windowID)
        try #require(session.paneGroup.paneIDs.count == 2)

        let left = try #require(session.paneGroup.paneIDs.first)
        let right = try #require(session.paneGroup.paneIDs.last)
        let leftSink = RecordingSink()
        let rightSink = RecordingSink()
        session.paneGroup.controller(for: left)?.bind(sink: leftSink)
        session.paneGroup.controller(for: right)?.bind(sink: rightSink)

        try harness.cli(["send-keys", "-t", left, "echo BACK_LEFT", "Enter"])
        try harness.cli(["send-keys", "-t", right, "echo BACK_RIGHT", "Enter"])

        for _ in 0..<80 where !(leftSink.text.contains("BACK_LEFT")
                                && rightSink.text.contains("BACK_RIGHT")) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(leftSink.text.contains("BACK_LEFT"), "after switching back the left pane did not resume streaming")
        #expect(rightSink.text.contains("BACK_RIGHT"), "after switching back the right pane did not resume streaming")
    }

    /// The full chain of dragging a divider: divider segment -> anchor pane -> `resize-pane` -> tmux ->
    /// `%layout-change` -> the new rectangle returns to the group.
    ///
    /// It verifies both ends beyond `PaneCommandTests.resizePaneMovesDivider`: the command is computed from the **divider segment**
    /// (is the anchor picked right, is the cell count computed right), and the **loop closes**: the rectangles in the group
    /// eventually follow tmux. The middle part is already covered by unit tests; what is wanted here is the two ends.
    ///
    /// It also pins an architectural commitment: dragging **does not change the controller**. Changing it would mean
    /// a whole-window RIS + capture on every drag step.
    @Test("Drag a divider: quantization lands and tmux brings back the new layout")
    func draggingDividerResizesThroughTmux() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "120", "-y", "40"])
        try harness.cli(["split-window", "-h", "-t", "%0"])

        let session = try await started(harness, sink: RecordingSink())
        defer { session.invalidate(); Task { await session.shutdown() } }
        try #require(session.paneGroup.paneIDs.count == 2)
        // There is no real view reporting bounds in headless, so measure once on its behalf (cell 10x20).
        session.paneGroup.noteCellSize(CGSize(width: 10, height: 20))

        let divider = try #require(session.paneGroup.dividers.first,
                                   "there should be a divider segment after the split")
        let anchor = try #require(divider.anchor)
        let controllerBefore = try #require(session.paneGroup.controller(for: anchor))
        let widthBefore = try #require(session.paneGroup.grid.rect(anchor)).cols

        // Drag left by 20 cells (200pt / 10pt).
        let command = try #require(
            session.paneGroup.resizeCommand(for: divider, pixelDelta: -200))
        #expect(command.size == widthBefore - 20, "quantization is wrong: got \(command.size)")
        session.resizePane(command.paneID, axis: command.axis, to: command.size)

        // Loop closed: wait for the rectangles in the group to catch up, not just the number on the tmux side.
        for _ in 0..<60
        where session.paneGroup.grid.rect(anchor)?.cols != command.size {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(session.paneGroup.grid.rect(anchor)?.cols == command.size, """
            The rectangles in the group did not catch up with tmux within 6 seconds (expected \(command.size), \
            got \(String(describing: session.paneGroup.grid.rect(anchor)?.cols)))
            """)
        #expect(session.paneGroup.controller(for: anchor) === controllerBefore,
                "dragging the divider replaced the controller: that amounts to a whole-window rebuild on every drag step")
    }

    /// `%layout-change` carries the complete layout, so the geometry is taken straight from the event: **without waiting for a snapshot**.
    ///
    /// The criterion is "synchronous": assert right after `applyLayout` returns, without a single `await`.
    /// The snapshot path goes through the reconciliation debounce of 30 ms + three list round trips, so a synchronous assertion would necessarily be red.
    /// The feel of dragging the window rides entirely on this one (two rounds of manual acceptance both got stuck here).
    @Test("A layout event drives the geometry directly, without waiting for a snapshot")
    func layoutEventDrivesGeometryWithoutSnapshot() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "120", "-y", "40"])
        try harness.cli(["split-window", "-h", "-t", "%0"])

        let session = try await started(harness, sink: RecordingSink())
        defer { session.invalidate(); Task { await session.shutdown() } }
        try #require(session.paneGroup.paneIDs.count == 2)
        let windowID = try #require(session.model.selectedWindowID)
        let ids = session.paneGroup.paneIDs
        let numbers = ids.map { String($0.dropFirst()) }
        let widthBefore = try #require(session.paneGroup.grid.rect(ids[0])).cols

        // Hand-build a layout string with "the divider moved to column 40", the pane set unchanged.
        // 40 + 1 divider cell + 79 = 120.
        let layout = "dead,120x40,0,0{40x40,0,0,\(numbers[0]),79x40,41,0,\(numbers[1])}"
        session.applyLayout(window: windowID, layout: layout)

        // Synchronous assertion: this line is the criterion of the whole fast path.
        #expect(session.paneGroup.grid.rect(ids[0])?.cols == 40,
                "the geometry did not follow on the spot (it was \(widthBefore) before the change): the event fast path did not take effect")
        #expect(session.paneGroup.grid.rect(ids[1])?.cols == 79)
        #expect(session.paneGroup.dividers.count == 1)
    }

    /// The fast path **handles pure geometry only**. As soon as the pane set changes it must exit in place and hand over to the snapshot path:
    /// rebuilding a new pane needs VT state (alternate_on, cursor, mouse mode, ...),
    /// none of which is in the layout string, and starting an episode from it would rebuild a wrong screen.
    @Test("The fast path does not take over when the pane set changes")
    func layoutFastPathIgnoresPaneSetChanges() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "120", "-y", "40"])

        let session = try await started(harness, sink: RecordingSink())
        defer { session.invalidate(); Task { await session.shutdown() } }
        let windowID = try #require(session.model.selectedWindowID)
        let before = session.paneGroup.grid

        // The layout suddenly has an extra %99: the group does not have it.
        session.applyLayout(window: windowID,
                            layout: "dead,120x40,0,0{60x40,0,0,0,59x40,61,0,99}")
        #expect(session.paneGroup.grid == before, "the fast path must not take over a change in the pane set")

        // The layout of another window must not touch us either.
        session.applyLayout(window: "@999", layout: "dead,40x10,0,0,0")
        #expect(session.paneGroup.grid == before)

        // A malformed string is rejected as a whole.
        session.applyLayout(window: windowID, layout: "not-a-layout")
        #expect(session.paneGroup.grid == before)
    }

    /// Closing one pane: it is removed from the group, and the remaining one **keeps the same controller**.
    @Test("After a pane is closed it is removed from the group, and the survivor does not change controller")
    func closingPaneRemovesItFromGroup() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "120", "-y", "40"])
        try harness.cli(["split-window", "-h", "-t", "%0"])

        let sink = RecordingSink()
        let session = try await started(harness, sink: sink)
        defer { session.invalidate(); Task { await session.shutdown() } }
        try #require(session.paneGroup.paneIDs.count == 2,
                     "precondition failed, got \(session.paneGroup.paneIDs)")
        let survivor = try #require(session.paneGroup.paneIDs.first)
        let doomed = try #require(session.paneGroup.paneIDs.last)
        let survivorController = try #require(session.paneGroup.controller(for: survivor))

        await session.closePane(doomed)
        try await waitForPanes(session, count: 1)

        #expect(session.paneGroup.paneIDs == [survivor],
                "got \(session.paneGroup.paneIDs)")
        #expect(session.paneGroup.controller(for: doomed) == nil)
        #expect(session.paneGroup.controller(for: survivor) === survivorController,
                "the surviving pane's controller was replaced")
        #expect(session.paneGroup.focusedPaneID == survivor,
                "focus did not fall back from the closed pane")
    }
}
