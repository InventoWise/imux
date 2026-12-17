import AppKit
import Foundation
import TmuxTestSupport
import SwiftTerm
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// During replay the renderer grid must equal the pane grid: this is why the first line of `PaneStateRestorer.restore`,
/// `sink.resize`, exists. In the GUI path `TerminalViewSink.resize`
/// was once a no-op (assuming "layout has already aligned the size"), but the episode rebuild happens in
/// `makeNSView`, where the view frame is still .zero and SwiftTerm sits at the options' 80x24;
/// replaying a 104x43 capture pushes the top content into scrollback, then the first layout
/// stretches the terminal to 43 rows and the content is pulled back, while the cursor, anchored to a content row, moves down with it: from then on every
/// incremental byte is drawn on an offset row. Phase 2 manual acceptance sheet item 6, measured: after creating a new tab the
/// prompt is at the top but typed echo appears in the middle of the screen (on the tmux side cursor=(17,3) is completely normal;
/// the misalignment exists only in the renderer).
@Suite("Replay grid sync", .serialized, .tmux(.session))
@MainActor
struct RestoreGridTests {
    /// Isolated socket: never touch the user's default server.
    /// Same shape as EpisodeTests.Harness, deliberately duplicated: a self-contained test suite takes priority over
    /// DRY (existing project convention). Strictly checking the exit code is also an existing convention (lesson of T7).
    private struct Harness {
        let socket: String
        let tmux: String

        init() throws {
            socket = "imux-grid-\(UUID().uuidString.prefix(8))"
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
                throw Failure.command(
                    args: args, status: process.terminationStatus,
                    stderr: String(decoding: errData, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return String(decoding: outData, as: UTF8.self)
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
                    "[RestoreGridTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }

        enum Failure: Error, CustomStringConvertible {
            case command(args: [String], status: Int32, stderr: String)
            var description: String {
                guard case .command(let args, let status, let stderr) = self else { return "" }
                return "tmux \(args.joined(separator: " ")) exit code \(status): \(stderr)"
            }
        }
    }

    @Test func restoreBeforeFirstLayoutKeepsLiveEchoOnCursorRow() async throws {
        let harness = try Harness()
        // Use printf + sleep rather than an interactive shell: screen content and cursor position are fully deterministic
        // (MARKER on row 0, the cursor right after it), unaffected by the user's shell configuration.
        try harness.cli(["new-session", "-d", "-s", "t", "-x", "104", "-y", "43",
                         "printf MARKER; sleep 300"])
        defer { harness.kill() }

        var seen = false
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            if (try harness.cli(["capture-pane", "-p", "-t", "%0"])).contains("MARKER") {
                seen = true
                break
            }
        }
        #expect(seen, "MARKER did not appear within 4 seconds, precondition failed")

        // Report rows/cols as 43x104: the control client's reported size is also one of the inputs constraining the window size;
        // reporting 24x80 would shrink the just-created 104x43 window and the premise would be gone.
        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmux, socketName: harness.socket,
            sessionName: "t", rows: 43, cols: 104))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let snapshot = try await TmuxSnapshot.fetch(using: client)
        let paneInfo = try #require(snapshot.pane("%0"))
        #expect(paneInfo.width == 104 && paneInfo.height == 43,
                "precondition: the pane should stay 104x43, actual \(paneInfo.width)x\(paneInfo.height)")

        // Mirror IMuxTerminalView.makeNSView exactly: frame is .zero (not laid out yet),
        // the terminal grid sits at the options' 80x24.
        var options = TerminalOptions.default
        options.cols = 80
        options.rows = 24
        options.scrollback = 5000
        options.regionalIndicatorWidth = .narrow
        let view = TerminalView(frame: .zero, font: nil, options: options)
        let sink = TerminalViewSink(view: view)

        try await PaneStateRestorer.restore(pane: paneInfo, into: sink, using: client)

        // Minimal equivalent of the first layout settling: what processSizeChange does on a geometry difference is
        // terminal.resize (without softReset).
        view.getTerminal().resize(cols: 104, rows: 43)

        // The first incremental byte after the stream opens (PaneController.handleOutput -> sink.feed).
        sink.feed(Array("X".utf8))

        let snap = TerminalSnapshot(terminal: view.getTerminal())
        let rows = snap.cells.map { row in
            row.map { $0.width == 0 ? "" : $0.character }.joined()
        }
        let markerRow = rows.firstIndex { $0.contains("MARKER") }
        let joined = rows.enumerated().filter { !$0.element.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { "\($0.offset): \($0.element.trimmingCharacters(in: .whitespaces))" }
            .joined(separator: "\n")
        #expect(rows.contains { $0.contains("MARKERX") },
                """
                After replay the first incremental byte should land after MARKER (the cursor row), \
                the actual cursor is at (\(snap.cursorX),\(snap.cursorY)), MARKER is on row \
                \(markerRow.map(String.init) ?? "nil"). Non-empty rows:
                \(joined)
                """)
    }
}
