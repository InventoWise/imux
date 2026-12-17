import Foundation
import TmuxTestSupport
import SwiftTerm
import SwiftUI
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// SwiftTerm's grid must match tmux's `pane_width`: `%output` is the pane's raw bytes,
/// the shell / `ls` lay out by tmux's column count, and a renderer one column short wraps file names mid-way
/// (user screenshot, 2026-10-16: `shopify.app.de` / `v.toml`).
///
/// Measured before the fix (Menlo default font size, cell 8pt): SwiftTerm deducts a 17pt scroller reservation from the frame,
/// while the group back-computes the cell as `bounds / cols` (8.13-8.33, drifting with the window); in one resize
/// tmux was caught at 132 columns and SwiftTerm at 130.
@Suite("Terminal grid matches tmux's column count", .serialized, .tmux(.session))
@MainActor
struct TerminalGridSyncTests {
    /// Isolated socket, never touch the default server. Written the same way as the Harness of other suites (self-contained first).
    private struct Harness {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux: String
        init() throws { tmux = try TmuxDiscovery.find().path }

        @discardableResult
        func cli(_ args: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmux)
            process.arguments = ["-L", socket] + args
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }

        func kill() { _ = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux) }
    }

    private func terminalViews(in root: NSView) -> [FocusClaimingTerminalView] {
        if let terminal = root as? FocusClaimingTerminalView { return [terminal] }
        return root.subviews.flatMap { terminalViews(in: $0) }
    }

    /// `paneID -> pane_width`.
    private func paneWidths(_ harness: Harness) throws -> [String: Int] {
        let out = try harness.cli(["list-panes", "-t", "t", "-F", "#{pane_id} #{pane_width}"])
        var widths: [String: Int] = [:]
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 2, let width = Int(parts[1]) { widths[String(parts[0])] = width }
        }
        return widths
    }

    /// A view-layer criterion that needs no tmux: if the frame is exactly `cols x cell` wide, SwiftTerm lays out `cols` columns.
    /// Before the fix the 17pt scroller reservation made it lay out `cols - 3`.
    @Test("The frame is given in whole cells, and SwiftTerm lays out no fewer columns")
    func exactFrameYieldsExactColumns() throws {
        let view = FocusClaimingTerminalView(frame: .zero, font: nil, options: .default)
        view.hideScroller()
        view.setFrameSize(NSSize(width: 1000, height: 600))
        let cols = view.getTerminal().cols
        let cell = view.getOptimalFrameSize().width / CGFloat(cols)
        for want in [40, 81, 90, 133] {
            view.setFrameSize(NSSize(width: (CGFloat(want) * cell).rounded(.up), height: 600))
            #expect(view.getTerminal().cols == want, "the frame gave \(want) cells")
        }
    }

    @Test("After resizing the window and splitting, every SwiftTerm's column count always equals tmux's pane_width")
    func gridMatchesPaneWidthAcrossResizesAndSplits() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "80", "-y", "24"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        let tab = try #require(session.model.tabs(in: sid).first)

        let hosting = NSHostingView(rootView: ContentView(session: session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        try await session.select(windowID: tab.windowID)

        var transient: [String] = []
        var settled: [String] = []
        /// Wait for tmux to settle (the same width read several times in a row), checking every frame meanwhile: the grid in the view
        /// equals the rectangle the group got from `%layout-change`: SwiftTerm must not take liberties with the frame.
        func settle(_ label: String) async throws {
            var last: [String: Int] = [:]
            var stable = 0
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while stable < 8, ContinuousClock.now < deadline {
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
                let group = session.paneGroup
                if group.zoomedPaneID == nil {
                    for view in terminalViews(in: hosting) {
                        guard let paneID = view.paneID,
                              let rect = group.grid.panes.first(where: { $0.paneID == paneID })
                        else { continue }
                        let cols = view.getTerminal().cols
                        if cols != rect.cols {
                            transient.append("\(label) \(paneID): group \(rect.cols) view \(cols)")
                        }
                    }
                }
                let now = try paneWidths(harness)
                stable = now == last ? stable + 1 : 0
                last = now
            }
            hosting.layoutSubtreeIfNeeded()
            for view in terminalViews(in: hosting) {
                guard let paneID = view.paneID, let width = last[paneID] else { continue }
                let cols = view.getTerminal().cols
                if cols != width { settled.append("\(label) \(paneID): tmux \(width) view \(cols)") }
            }
        }

        for width in [1400, 1300, 1150, 1000, 1240, 900, 1380, 820] {
            window.setContentSize(NSSize(width: width, height: 800))
            try await settle("width=\(width)")
        }
        try harness.cli(["split-window", "-h", "-t", "t"])
        try await settle("split")
        for width in [1200, 960, 1333] {
            window.setContentSize(NSSize(width: width, height: 800))
            try await settle("split width=\(width)")
        }

        #expect(settled.isEmpty, "after settling SwiftTerm and tmux disagree on column count: \(settled)")
        #expect(transient.isEmpty, "SwiftTerm changed the grid tmux gave by the frame: \(transient)")
        window.close()
        await session.shutdown()
    }

    /// Every row on screen and the cursor match tmux's `capture-pane` (trailing whitespace is not compared).
    private func screenDiffs(_ harness: Harness, _ view: FocusClaimingTerminalView) throws -> [String] {
        let captured = try harness.cli(["capture-pane", "-p", "-t", "t"])
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
        let cursor = try harness.cli(["display", "-p", "-t", "t", "#{cursor_y}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let terminal = view.getTerminal()
        var diffs: [String] = []
        if String(terminal.buffer.y) != cursor { diffs.append("cursor row iMux \(terminal.buffer.y) tmux \(cursor)") }
        for row in 0..<terminal.rows {
            let mine = terminal.getLine(row: row)?.translateToString(trimRight: true) ?? ""
            let theirs = row < captured.count ? captured[row] : ""
            if mine != theirs { diffs.append("row \(row) iMux [\(mine)] tmux [\(theirs)]") }
        }
        return diffs
    }

    /// When a pane is resized, tmux and SwiftTerm each move the existing rows by their own rules (tmux pulls back from the scrolled-away history,
    /// deleting from the bottom up to the cursor; SwiftTerm's rule differs). The row count matches but the content as a whole is off by one row:
    /// in the user screenshot of 2026-10-16 there was an extra green status bar of the tmux on the ssh side below the prompt, which tmux no longer had.
    /// Measured before the fix: after 42 -> 46 rows the tmux cursor is at row 44 and iMux's at row 45, with all 46 rows offset.
    @Test("After a resize, every row on screen and the cursor match tmux (no stale rows left)")
    func screenMatchesTmuxAfterResize() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "80", "-y", "24"])
        // Simulate the tmux on the other end of ssh: a status bar on the bottom row, the cursor on the row above it.
        let script = FileManager.default.temporaryDirectory
            .appendingPathComponent("imux-status-bar-\(UUID().uuidString).sh")
        try """
        L=$(tput lines); seq 1 $((L-3))
        printf '\\033[%d;1H\\033[42;30m[mx] 0:zsh  zsh\\033[K\\033[0m\\033[%d;1H' "$L" "$((L-1))"
        sleep 2
        """.write(to: script, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: script) }

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        let tab = try #require(session.model.tabs(in: sid).first)
        let hosting = NSHostingView(rootView: ContentView(session: session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        try await session.select(windowID: tab.windowID)
        try harness.cli(["send-keys", "-t", "t", "clear; sh \(script.path)", "Enter"])

        /// Poll until they agree (realignment waits for the size to settle); on timeout return the last diffs.
        func settledDiffs() async throws -> [String] {
            var diffs: [String] = ["view not obtained"]
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < deadline {
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(40))
                guard let view = terminalViews(in: hosting).first else { continue }
                diffs = try screenDiffs(harness, view)
                if diffs.isEmpty { return [] }
            }
            return diffs
        }

        var failures: [String] = []
        let drawn = try await settledDiffs()
        if !drawn.isEmpty { failures.append("after drawing: \(drawn.prefix(3))") }
        for height in [770, 740, 800, 785, 800] {
            window.setContentSize(NSSize(width: 1200, height: height))
            let diffs = try await settledDiffs()
            if !diffs.isEmpty { failures.append("height \(height): \(diffs.count) places, \(diffs.prefix(3))") }
        }
        #expect(failures.isEmpty, "\(failures)")
        window.close()
        await session.shutdown()
    }
}
