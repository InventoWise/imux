import Foundation
import Testing
@testable import TmuxCore

@Suite("State snapshot parsing")
struct TmuxStateTests {
    private func line(_ fields: [String]) -> String {
        fields.joined(separator: TmuxFormat.separatorString)
    }

    /// A measured line: saved_cursor_x / saved_cursor_y are empty strings on a new pane.
    /// The last four slots are the rectangle (left/top/right/bottom); a single 80x24 pane fills the whole window.
    /// T4: a placeholder pane_pid is appended at the end (the original measured line predates this field),
    /// otherwise the 32 slots would be rejected by the new guard `f.count >= 33`, and the several tests that reuse this fixture
    /// would all go red falsely.
    private let realPaneLine =
        "$0|@0|%0|0|1|80|24|/Users/tester/Projects|zsh|mac|12|3|0|1|1|0|0|0|0|0|23|||0|0|0|0|0" +
        "|0|0|79|23|12345"

    @Test("An empty numeric field parses as nil")
    func parsesPaneLineWithEmptyNumericFields() throws {
        let pane = try #require(TmuxPaneInfo.parse(realPaneLine))
        #expect(pane.paneID == "%0")
        #expect(pane.windowID == "@0")
        #expect(pane.sessionID == "$0")
        #expect(pane.width == 80)
        #expect(pane.height == 24)
        #expect(pane.currentPath == "/Users/tester/Projects")
        #expect(pane.currentCommand == "zsh")
        #expect(pane.cursorX == 12)
        #expect(pane.cursorY == 3)
        #expect(!(pane.alternateOn))
        #expect(pane.wrap)
        #expect(pane.cursorVisible)
        #expect(pane.scrollRegion == 0...23)
        // An empty field must become nil, not crash or be treated as 0.
        #expect(pane.savedCursorX == nil)
        #expect(pane.savedCursorY == nil)
        #expect(pane.mouseMode == .off)
    }

    @Test("Mouse mode parsing")
    func parsesMouseModes() throws {
        // T4: a placeholder pane_pid is appended at the end, to reach the 33 slots required by the new guard.
        func mouseLine(any: Int, standard: Int, button: Int, all: Int, sgr: Int) -> String {
            "$0|@0|%0|0|1|80|24|/tmp|vim|t|0|0|1|1|1|0|0|0|0|0|23|||" +
            "\(any)|\(standard)|\(button)|\(all)|\(sgr)|0|0|79|23|12345"
        }
        #expect(TmuxPaneInfo.parse(mouseLine(any: 1, standard: 1, button: 0, all: 0, sgr: 0))?.mouseMode == .standard)
        #expect(TmuxPaneInfo.parse(mouseLine(any: 1, standard: 0, button: 1, all: 0, sgr: 1))?.mouseMode == .button)
        #expect(TmuxPaneInfo.parse(mouseLine(any: 1, standard: 0, button: 0, all: 1, sgr: 1))?.mouseMode == .all)
    }

    @Test("alt-screen pane parsing")
    func parsesAlternateScreenPane() throws {
        // T4: a placeholder pane_pid is appended at the end, to reach the 33 slots required by the new guard.
        let vimLine =
            "$0|@0|%3|1|1|80|24|/tmp|vim|vim|0|0|1|1|1|0|1|0|0|0|23|5|7|1|0|0|1|1|0|0|79|23|54321"
        let pane = try #require(TmuxPaneInfo.parse(vimLine))
        #expect(pane.alternateOn)
        #expect(pane.applicationCursorKeys)
        #expect(pane.savedCursorX == 5)
        #expect(pane.savedCursorY == 7)
        #expect(pane.mouseMode == .all)
        #expect(pane.mouseSGR)
    }

    /// When a field's content contains `|`, **the fields after it are still correct** — the criterion is "not shifted", not "does not crash".
    /// The window name is typed by the user (wired to the rename box since T4), and `build|test` is not at all far-fetched.
    @Test("A | in the window name does not shift the fields after it")
    func windowNameContainingPipeKeepsLaterFieldsAligned() throws {
        let window = try #require(TmuxWindowInfo.parse(line(
            ["$0", "@1", "1", "1", "fd19,80x24,0,0", "0", "build|test"])))
        #expect(window.name == "build|test")
        #expect(window.isActive, "window_active was shifted by the | in the name")
        #expect(window.layout == "fd19,80x24,0,0", "window_layout was shifted")
    }

    /// The session name is likewise typed by the user, and is also in the last slot.
    @Test("A | in the session name does not shift the fields before it")
    func sessionNameContainingPipeKeepsEarlierFieldsIntact() throws {
        let session = try #require(TmuxSessionInfo.parse(line(["$3", "2", "17", "/Users/x/proj", "work|play"])))
        #expect(session.name == "work|play")
        #expect(session.path == "/Users/x/proj")
        #expect(session.attachedClients == 2, "session_attached was shifted by the | in the name")
        #expect(session.activity == 17)
    }

    /// Captured live (tmux 3.6a, isolated socket): after `new-session -s 'x|y' -c '…/a|b'`, `list-sessions -F <format>`,
    /// with only the temp-directory prefix shortened. The path is sanitized server-side into `a_b`, and the `|` in the name stays intact in the last slot.
    @Test("session_path is sanitized server-side, the name is still in the last slot")
    func sessionPathIsSanitizedAndNameStaysLast() throws {
        #expect(TmuxSessionInfo.format.contains(TmuxFormat.sanitized("session_path")))
        #expect(TmuxSessionInfo.format.hasSuffix("#{session_name}"))
        let real = "$0|0|1792158266|/private/tmp/scratchpad/a_b|x|y"
        let session = try #require(TmuxSessionInfo.parse(real))
        #expect(session.path == "/private/tmp/scratchpad/a_b")
        #expect(session.name == "x|y")
        #expect(session.activity == 1792158266)
    }

    /// The pane's three free-text fields rely on **server-side sanitization** to guarantee no `|` (there are three of them,
    /// and moving to the end could save only one). So what is guarded here is the format string itself: as soon as someone
    /// writes `#{pane_title}` back in directly, a title containing `|` would shift the 18 VT state bits behind it
    /// — `PaneStateRestorer` synthesizes state from them, and the symptom is
    /// "the terminal behaves strangely after switching back to this tab", the hardest class of bug to attribute.
    @Test("The pane's free-text fields are all wrapped in server-side sanitization")
    func paneFormatSanitizesFreeTextFields() {
        for variable in ["pane_current_path", "pane_current_command", "pane_title"] {
            #expect(TmuxPaneInfo.format.contains(TmuxFormat.sanitized(variable)),
                    "\(variable) is not wrapped in TmuxFormat.sanitized(...)")
            #expect(!TmuxPaneInfo.format.contains("#{\(variable)}"),
                    "\(variable) still has one bare reference")
        }
    }

    /// T4: `pane_pid` goes at the **end** of the format — a purely numeric field, not subject to the
    /// `|` sanitization constraint of `TmuxFormat` (a number cannot contain `|`), and the parent-chain walk of port forensics (`PortAttributor`)
    /// relies on it to attribute a listening process to a specific pane. Asserting `mouseMode`/`cursorX` and not just
    /// `panePID` itself is so that the test name "at the end it does not shift the VT state bits" is really
    /// verified, rather than only testing that the new field itself parses correctly.
    @Test("The pane format carries pane_pid, and at the end it does not shift the VT state bits")
    func parsesPanePID() {
        // After pane_pid only the two optional slots, the error flag and @imux_exit, remain.
        #expect(TmuxPaneInfo.format.hasSuffix(
            "#{pane_pid}|" + PaneErrorOutput.format + "|" + TmuxFormat.sanitized("@imux_exit")))
        let line = ([
            "$0", "@1", "%2", "0", "1", "80", "24", "/tmp", "zsh", "t",
            "0", "0", "0", "1", "1", "0", "0", "0", "0", "0", "23", "", "",
            "0", "0", "0", "0", "0", "0", "0", "79", "23", "38802",
        ]).joined(separator: "|")
        let pane = TmuxPaneInfo.parse(line)
        #expect(pane?.panePID == 38802)
        #expect(pane?.cursorX == 0)
        #expect(pane?.mouseMode == .off)
    }

    /// I-3: the field-count guard of `parse` is anchored to `formatFields.count`, not a bare number `33`
    /// kept in sync with the index table by hand. This test pins down "the array really has 33 entries" — if someone
    /// deletes or adds a wrong entry in `formatFields`, the index table (`f[0]`…`f[32]`) would immediately
    /// disagree, and this test blows up first, rather than leaving production to crash on an out-of-range index.
    ///
    /// The same number also guards the stable projection: the projection lists fields by hand, and when `formatFields` grows or shrinks one must
    /// go back and decide whether the new field enters `equalsIgnoringVolatile`, otherwise it would be treated as volatile by default
    /// and the periodic refresh would never see its changes. 35 slots = 23 stable/visible fields + 12 VT/cursor/mouse
    /// volatile fields (see the comment of that function). Change the projection before changing this number.
    @Test("The field count of formatFields and the parsing guard are anchored to the same data")
    func formatFieldsCountMatchesGuard() {
        #expect(TmuxPaneInfo.formatFields.count == 35)
        #expect(TmuxPaneInfo.requiredFieldCount == 33)
    }

    /// `@imux_exit` is the trailing optional slot: empty / `0:…` / `1:…` / garbage / containing `|` (sanitized server-side into `_`).
    @Test("@imux_exit parsing", arguments: [
        ("", nil as PaneExit?),
        ("0:1760000000", PaneExit(code: 0, epoch: 1_760_000_000)),
        ("1:1760000000", PaneExit(code: 1, epoch: 1_760_000_000)),
        ("garbage", nil),
        ("1:", nil),
        (":5", nil),
        ("1_2:3", nil),
        ("1:2:3", nil),
        ("-1:5", nil),
    ])
    func parsesLastExit(text: String, expected: PaneExit?) throws {
        let pane = try #require(TmuxPaneInfo.parse(realPaneLine + "|" + text))
        #expect(pane.lastExit == expected)
        #expect(pane.panePID == 12345)
    }

    @Test("Current format: the error flag is one slot before @imux_exit", arguments: [("1", true), ("0", false), ("", false)])
    func parsesErrorVisible(flag: String, expected: Bool) throws {
        let pane = try #require(TmuxPaneInfo.parse(realPaneLine + "|" + flag + "|1:1760000000"))
        #expect(pane.errorVisible == expected)
        #expect(pane.lastExit == PaneExit(code: 1, epoch: 1_760_000_000))
    }

    /// The error format is evaluated only on the server side (unit tests cannot prove the regex is right; end to end see `PaneStatusSubscriptionTests`),
    /// so what is guarded here is that it can be inserted as is into double quotes / single quotes and `#{?…,1,0}`.
    @Test("The error regex contains no characters that tmux quotes or formats would eat")
    func errorPatternIsQuoteSafe() {
        for ch in ["\\", "$", ",", "}", "#", "'", "\""] {
            #expect(!PaneErrorOutput.pattern.contains(ch), "contains \(ch)")
        }
    }

    /// Line-by-line matching on the Swift side (used for `capture-pane`). Whether it agrees with the tmux side is compared by `PaneStatusSubscriptionTests`.
    @Test("Error line numbers in capture-pane text")
    func errorRowsInCapture() {
        let lines = ["ok", "[ERROR] [Startup] refusing", "[INFO] no ERROR here",
                     "[12:00:00.000] ERROR (api): boom", "TypeError: x", "0 errors", "panic: x"]
        #expect(PaneErrorOutput.errorRows(in: lines) == [1, 3, 4, 6])
    }

    @Test("A line missing the last slot is still parseable, lastExit is empty")
    func lineWithoutExitFieldParses() throws {
        let pane = try #require(TmuxPaneInfo.parse(realPaneLine))
        #expect(pane.lastExit == nil)
    }

    /// The stable projection of the periodic refresh: only a cursor / session_activity change does not count as a change; a command or lastExit change does.
    @Test("Stable projection: a cursor change is not a change, a command / exit code change is")
    func volatileProjection() throws {
        func snap(_ line: String, activity: Int = 1) throws -> TmuxSnapshot {
            TmuxSnapshot(
                sessions: [TmuxSessionInfo(sessionID: "$0", name: "a", attachedClients: 1, activity: activity)],
                windows: [], panes: [try #require(TmuxPaneInfo.parse(line))])
        }
        let base = try snap(realPaneLine)
        // The cursor_x/y of realPaneLine is 12|3; change it to 40|9.
        let cursorMoved = try snap(realPaneLine.replacingOccurrences(of: "|mac|12|3|", with: "|mac|40|9|"))
        #expect(base != cursorMoved, "Premise: full equality considers them different")
        #expect(base.equalsIgnoringVolatile(cursorMoved))
        #expect(base.equalsIgnoringVolatile(try snap(realPaneLine, activity: 99)))
        let command = try snap(realPaneLine.replacingOccurrences(of: "|zsh|", with: "|ssh|"))
        #expect(!base.equalsIgnoringVolatile(command))
        let exit = try snap(realPaneLine + "|1:1760000000")
        #expect(!base.equalsIgnoringVolatile(exit))
    }

    /// The sequence number is used only to judge newer vs. older and **must not** take part in equality — StateReconciler relies on
    /// `snapshot != latest` to decide "content unchanged, do not publish", and counting it in would defeat deduplication on the spot.
    @Test("Snapshot equality ignores the sequence number")
    func snapshotEqualityIgnoresSequence() throws {
        let panes = [try #require(TmuxPaneInfo.parse(realPaneLine))]
        let a = TmuxSnapshot(sessions: [], windows: [], panes: panes, sequence: 1)
        let b = TmuxSnapshot(sessions: [], windows: [], panes: panes, sequence: 999)
        #expect(a == b)
    }

    /// The rectangle (`pane_left/top/right/bottom`) is in the **last four slots** of the format.
    /// The position is not arbitrary: they must come after the three server-side-sanitized free-text fields,
    /// under the same protection as those 18 VT state bits — if shifted, a misplaced layout would be drawn,
    /// and a misplaced layout reports no error.
    @Test("A pane line contains the rectangle")
    func parsesPaneRect() throws {
        let pane = try #require(TmuxPaneInfo.parse(realPaneLine))
        #expect(pane.left == 0)
        #expect(pane.top == 0)
        #expect(pane.right == 79)
        #expect(pane.bottom == 23)
        #expect(pane.rect == PaneRect(paneID: "%0", left: 0, top: 0, right: 79, bottom: 23))
    }

    @Test("Malformed lines are rejected", arguments: [
        "garbage",
        "",
        // An old-format line missing the rectangle fields: one slot short and the whole thing is rejected — it must not "treat a missing rectangle as 0,0,0,0 and make do".
        // That would give a perfectly valid-looking 1x1 rectangle, and the layout would be quietly drawn wrong.
        "$0|@0|%0|0|1|80|24|/tmp|zsh|t|0|0|0|1|1|0|0|0|0|0|23|||0|0|0|0|0",
    ])
    func rejectsMalformedPaneLine(line: String) {
        #expect(TmuxPaneInfo.parse(line) == nil)
    }

    @Test("The snapshot builds a grid per window")
    func snapshotBuildsGridPerWindow() {
        func pane(_ id: String, window: String,
                  _ left: Int, _ top: Int, _ right: Int, _ bottom: Int) -> TmuxPaneInfo {
            TmuxPaneInfo(
                sessionID: "$0", windowID: window, paneID: id, index: 0, isActive: false,
                width: right - left + 1, height: bottom - top + 1,
                currentPath: "/tmp", currentCommand: "zsh", title: "t",
                cursorX: 0, cursorY: 0, alternateOn: false, wrap: true, cursorVisible: true,
                insertMode: false, applicationCursorKeys: false, applicationKeypad: false,
                originMode: false, scrollRegion: 0...23, savedCursorX: nil, savedCursorY: nil,
                mouseMode: .off, mouseSGR: false,
                left: left, top: top, right: right, bottom: bottom)
        }
        let snapshot = TmuxSnapshot(sessions: [], windows: [], panes: [
            pane("%0", window: "@0", 0, 0, 59, 39),
            pane("%1", window: "@0", 61, 0, 119, 39),
            pane("%2", window: "@1", 0, 0, 79, 23),
        ])

        let grid = snapshot.grid(inWindow: "@0")
        #expect(grid.cols == 120)
        #expect(grid.rows == 40)
        #expect(grid.panes.map(\.paneID) == ["%0", "%1"])
        #expect(grid.dividers().count == 1)

        #expect(snapshot.grid(inWindow: "@1").cols == 80)
        #expect(snapshot.grid(inWindow: "@9").panes.isEmpty, "a nonexistent window gives an empty grid")
    }

    @Test("A window line contains the layout")
    func parsesWindowLineWithLayout() throws {
        let line = "$0|@1|1|1|fd19,80x24,0,0{30x24,0,0,1,49x24,31,0,2}|0|renamed win"
        let window = try #require(TmuxWindowInfo.parse(line))
        #expect(window.windowID == "@1")
        #expect(window.name == "renamed win")
        #expect(window.isActive)
        #expect(window.layout.contains("{"))
    }

    @Test("The snapshot groups by parent-child")
    func snapshotGroupsChildrenUnderParents() throws {
        let snapshot = TmuxSnapshot(
            sessions: [TmuxSessionInfo(sessionID: "$0", name: "spike", attachedClients: 1, activity: 0)],
            windows: [TmuxWindowInfo(sessionID: "$0", windowID: "@0", index: 0,
                                     name: "zsh", isActive: true, layout: "b25d,80x24,0,0,0")],
            panes: [try #require(TmuxPaneInfo.parse(realPaneLine))])
        #expect(snapshot.windows(inSession: "$0").map(\.windowID) == ["@0"])
        #expect(snapshot.panes(inWindow: "@0").map(\.paneID) == ["%0"])
        #expect(snapshot.panes(inWindow: "@9") == [])
    }

    // MARK: - An error response must not be treated as empty data

    /// The three list commands of `TmuxSnapshot.fetch` are sent concurrently, and previously went straight to
    /// `compactMap(parse)` — the body of `%error` is not a format line and would be dropped wholesale,
    /// so "the command failed" and "this server has no window at all" looked exactly the same to the caller,
    /// and `AppModel.apply()` would accept it as is: the session list cleared, the tab strip cleared.
    /// `fetch` itself needs a real client to run, but this criterion is pure, so test it directly.
    @Test("Throws when any list command returns %error, rather than handing back an empty snapshot")
    func snapshotRejectsErrorResponses() throws {
        let ok = CommandResponse(command: 1, lines: [], isError: false)
        let failed = CommandResponse(command: 2, lines: ["no server running"], isError: true)

        #expect(throws: Never.self) { try TmuxSnapshot.requireSuccess([ok, ok, ok]) }

        // Make each of the three positions fail once — an implementation that checks only the first response would miss the last two.
        for position in 0..<3 {
            var responses = [CommandResponse](repeating: ok, count: 3)
            responses[position] = failed
            #expect(throws: TmuxSnapshot.SnapshotError.commandFailed(
                command: 2, detail: "no server running")) {
                try TmuxSnapshot.requireSuccess(responses)
            }
        }
    }
}
