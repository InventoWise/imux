import Foundation
import Testing
@testable import TmuxCore

/// Foundation of the size model: **the window size is driven solely by `refresh-client -C`**,
/// and the pane split is left to tmux.
///
/// Why this needs a test guarding it: in Phase 1/2 `PaneController.applyResize` sent both
/// `resize-pane -t <pane> -x -y` and `refresh-client -C`, and **nobody knew which one was taking effect**
/// — with both sent, either one failing wouldn't turn a test red. Phase 3 will take `resize-pane` off
/// this path (under splits it is wrong: measured `resize-pane -t %0 -x 80` reports no error and
/// squeezes the neighbor to 1 column), and before removing it we must prove the remaining one can carry on by itself.
@Suite("Client size drives window", .serialized)
struct ClientSizeTests {
    /// Poll until arrival rather than a fixed sleep: `refresh-client` takes effect asynchronously,
    /// and a fixed wait is either slow or falsely red on a busy machine.
    private func waitForWindowSize(
        _ harness: TmuxHarness, expected: String, timeout: Duration = .seconds(5)
    ) async throws -> String {
        let deadline = ContinuousClock.now + timeout
        var last = ""
        while ContinuousClock.now < deadline {
            last = (try harness.cli(["list-windows", "-t", harness.sessionName,
                                     "-F", "#{window_width}x#{window_height}"]))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if last == expected { return last }
            try await Task.sleep(for: .milliseconds(50))
        }
        return last
    }

    /// After a split `refresh-client -C` still drives the **whole window** size, and the split is done by tmux itself.
    /// The single-pane case is a special case of it (formerly a separate test, now merged here).
    /// The assertion is written as "each pane plus the divider exactly equals the window width" rather than hardcoding a particular split —
    /// the split is a tmux implementation detail (it may round to either side),
    /// while "adds up with no gap" is the invariant we really depend on:
    /// the layout positions rectangles absolutely, and any gap or overlap would draw wrongly.
    @Test("After a split: refresh-client -C drives the whole window, panes are split by tmux and fit exactly")
    func clientSizeDrivesSplitWindowAndPanesTile() async throws {
        let harness = try TmuxHarness()
        try harness.makeSession(cols: 80, rows: 24)
        defer { harness.kill() }
        try harness.cli(["split-window", "-h", "-t", harness.sessionName])

        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmuxPath, socketName: harness.socketName,
            sessionName: harness.sessionName, rows: 24, cols: 80))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        // // Deliberately send **only** this one — no resize-pane. That is the proposition under test: if the window size didn't follow,
        // // the thing actually changing the size is resize-pane, and the "group level reports size, panes only receive and don't send" of §50 doesn't hold.
        let response = try await client.run("refresh-client -C 120x40")
        #expect(!response.isError, "refresh-client -C was rejected: \(response.text)")

        let size = try await waitForWindowSize(harness, expected: "120x40")
        #expect(size == "120x40", "window size didn't follow after the split (got \(size))")

        // // Vertical split: the widths of the two panes + 1 divider cell = window width; each height equals the window height.
        let rects = try harness.cli([
            "list-panes", "-t", harness.sessionName,
            "-F", "#{pane_left} #{pane_right} #{pane_top} #{pane_bottom}",
        ])
        .split(separator: "\n")
        .map { line -> (l: Int, r: Int, t: Int, b: Int) in
            let f = line.split(separator: " ").map { Int($0) ?? -1 }
            return (f[0], f[1], f[2], f[3])
        }
        try #require(rects.count == 2, "there should be 2 panes, got \(rects.count)")
        let sorted = rects.sorted { $0.l < $1.l }
        #expect(sorted[0].l == 0, "left pane isn't flush with the left border: \(sorted[0])")
        #expect(sorted[1].r == 119, "right pane isn't flush with the right border (window width 120): \(sorted[1])")
        #expect(sorted[1].l == sorted[0].r + 2, """
            The two panes aren't separated by exactly 1 divider cell: left R=\(sorted[0].r), right L=\(sorted[1].l). \
            The rectangle layout positions by "the divider is always 1 cell"; if this doesn't hold, gaps or overlaps are drawn
            """)
        for rect in sorted {
            #expect(rect.t == 0 && rect.b == 39,
                    "under a vertical split panes should fill the window height 0…39, got \(rect.t)…\(rect.b)")
        }
    }
}
