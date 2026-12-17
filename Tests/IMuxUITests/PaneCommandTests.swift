import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// Pane command layer: split / kill / resize hitting real tmux.
@Suite("pane commands", .serialized, .tmux(.session))
@MainActor
struct PaneCommandTests {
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

        /// Teardown is judged by the **process table**, not by tmux's replies.
        ///
        /// The old implementation only sent `kill-server`, then judged alive/dead by "whether the output of `list-sessions` contains `$`".
        /// Neither holds: a still-attached `-CC` client survives `kill-server`,
        /// and a live server with no sessions replies "exit code 0 + empty output", which was read as
        /// dead — so teardown deleted the socket file and left, permanently orphaning two processes.
        /// See `TmuxSocketReaper` for the full chain of evidence.
        func kill() {
            let survivors = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux)
            if !survivors.isEmpty {
                FileHandle.standardError.write(Data(
                    "[PaneCommandTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }

        func paneIDs() throws -> Set<String> {
            Set(try cli(["list-panes", "-s", "-t", "uitest", "-F", "#{pane_id}"])
                .split(separator: "\n").map(String.init))
        }

        func path(of paneID: String) throws -> String {
            try cli(["display-message", "-p", "-t", paneID, "#{pane_current_path}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func rect(_ paneID: String) throws -> String {
            try cli(["display-message", "-p", "-t", paneID,
                     "#{pane_left},#{pane_top},#{pane_right},#{pane_bottom}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func started(_ harness: Harness) async throws -> IMuxSession {
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let first = try #require(session.model.sessions.first)
        try await session.select(sessionID: first.sessionID)
        return session
    }

    /// Wait for a pane's cwd to become the expected value — `cd` must wait until the shell has really finished.
    private func waitForPath(_ harness: Harness, pane: String, expected: String) async throws {
        for _ in 0..<50 where (try? harness.path(of: pane)) != expected {
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Splitting right: both have the same top edge and different left edges; splitting down: both have the same left edge and different top edges.
    @Test("the split direction decides how the two panes are laid out", arguments: [SplitDirection.right, .down])
    func splitArrangesPanesByDirection(_ direction: SplitDirection) async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "120", "-y", "40"])
        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }

        await session.splitPane("%0", direction)

        let panes = try harness.paneIDs()
        try #require(panes.count == 2, "got \(panes)")
        let other = try #require(panes.subtracting(["%0"]).first)
        // rect is left,top,right,bottom: index 0 = left edge, 1 = top edge.
        let first = try harness.rect("%0").split(separator: ",").map(String.init)
        let second = try harness.rect(other).split(separator: ",").map(String.init)
        let (same, differs) = direction == .right ? (1, 0) : (0, 1)
        #expect(first[same] == second[same], "\(direction) split: \(first) / \(second)")
        #expect(first[differs] != second[differs], "\(direction) split: \(first) / \(second)")
    }

    /// This guards the pitfall measured at T0: the format-expansion context of `-c '#{pane_current_path}'`
    /// is tmux's **active pane**, not the target of `-t`. So the test must deliberately
    /// separate the two — leave the active pane at dirA and send the split to the pane in dirB.
    /// If they are not separated (the two coincide), a wrong implementation passes just the same and this test is empty.
    @Test("the new pane inherits the target pane's working directory, not the tmux active pane's")
    func splitInheritsTargetPaneDirectoryNotActiveOne() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let dirA = "/private/tmp/imux-split-a-\(UUID().uuidString.prefix(6))"
        let dirB = "/private/tmp/imux-split-b-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: dirB, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(atPath: dirA)
            try? FileManager.default.removeItem(atPath: dirB)
        }

        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "120", "-y", "40", "-c", dirA])
        try harness.cli(["split-window", "-h", "-t", "%0", "-c", dirB])
        // Pull the active pane back to %0 (dirA) — but the target is %1 (dirB).
        try harness.cli(["select-pane", "-t", "%0"])
        try await waitForPath(harness, pane: "%1", expected: dirB)

        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }
        let before = try harness.paneIDs()

        await session.splitPane("%1", .down)

        let created = try #require(harness.paneIDs().subtracting(before).first,
                                   "no pane was created")
        var actual = try harness.path(of: created)
        for _ in 0..<30 where actual != dirB {
            try await Task.sleep(for: .milliseconds(100))
            actual = try harness.path(of: created)
        }
        #expect(actual == dirB, """
            The new pane landed in \(actual), it should be the target pane's \(dirB). \
            Landing in \(dirA) means the `-c` format was expanded on the **active pane**
            """)
    }

    /// The `#` in a directory name must round-trip unchanged: the argument of `-c` is expanded by tmux as a format
    /// (the previous test went wrong exactly through this mechanism), and without escaping `#{...}` would be replaced
    /// and `#(...)` would **execute a shell command**.
    ///
    /// Both design decisions were forced by mutation testing, and deleting either makes this test empty:
    ///
    /// 1. **Use `#S` in the directory name rather than just any `#`**. `#` followed by a lowercase letter is not any tmux
    ///    alias and passes through unchanged — with `h#abc` as the name, removing `formatEscape`
    ///    leaves the test green. `#S` expands to the session name (`uitest`), which is the real criterion.
    /// 2. **The active pane must be separate from the split target**. The first version made them coincide, so tmux itself
    ///    expanding `#{pane_current_path}` gave the correct path, and **our escaping was never
    ///    called** — swap the implementation for that rejected naive form and the tests are still all green.
    @Test("# in a directory name is not format-expanded")
    func splitEscapesHashInPath() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let dir = "/private/tmp/imux-h#S-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "120", "-y", "40"])
        try harness.cli(["split-window", "-h", "-t", "%0"])
        // Use send-keys to make the shell cd there itself, bypassing tmux's format expansion of `-c` —
        // otherwise even the test's precondition would be polluted by the same pit.
        try harness.cli(["send-keys", "-t", "%1", "cd '\(dir)'", "Enter"])
        try await waitForPath(harness, pane: "%1", expected: dir)
        try #require(try harness.path(of: "%1") == dir, "precondition does not hold: %1 did not enter the target directory")
        // The active pane stays at %0: the path of target %1 can only come through our own reading and escaping.
        try harness.cli(["select-pane", "-t", "%0"])

        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }
        let before = try harness.paneIDs()

        await session.splitPane("%1", .down)

        let created = try #require(harness.paneIDs().subtracting(before).first,
                                   "no pane was created")
        var actual = try harness.path(of: created)
        for _ in 0..<30 where actual != dir {
            try await Task.sleep(for: .milliseconds(100))
            actual = try harness.path(of: created)
        }
        #expect(actual == dir, """
            The path containing # did not round-trip unchanged, got \(actual). \
            `#S` in the path was expanded to the session name, meaning the formatEscape layer is missing
            """)
    }

    @Test("close a pane")
    func closePaneRemovesIt() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "120", "-y", "40"])
        try harness.cli(["split-window", "-h", "-t", "%0"])
        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }
        try #require(try harness.paneIDs().count == 2)

        await session.closePane("%1")

        #expect(try harness.paneIDs() == ["%0"])
        #expect(session.model.notice == nil, "a successful operation should not surface a notice")
    }

    /// A failure must be visible (the rule set by T4). The measured failure text is `no space for new pane`.
    @Test("a notice surfaces when a split fails")
    func splitFailureSurfacesNotice() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        // 2 rows high: one more cut leaves no room.
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "80", "-y", "2"])
        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }

        await session.splitPane("%0", .down)

        let notice = try #require(session.model.notice, "the split failed without any notice")
        #expect(notice.hasPrefix("Splitting failed"), "got [\(notice)]")
        #expect(try harness.paneIDs().count == 1, "it failed yet a pane was really created")
    }

    /// Dragging the divider lands. It also pins the measured conclusion: picking any pane on either side as the target will do,
    /// tmux moves the layout cell it belongs to.
    @Test("resizePane moves the divider")
    func resizePaneMovesDivider() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "uitest", "-x", "120", "-y", "40"])
        try harness.cli(["split-window", "-h", "-t", "%0"])
        let session = try await started(harness)
        defer { session.invalidate(); Task { await session.shutdown() } }

        session.resizePane("%0", axis: .column, to: 40)

        var width = ""
        for _ in 0..<50 where width != "40" {
            try await Task.sleep(for: .milliseconds(100))
            width = try harness.cli(["display-message", "-p", "-t", "%0", "#{pane_width}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        #expect(width == "40", "the divider did not move into place, got \(width)")
    }
}
