import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// Pane zoom (spec 2026-10-15 §3). Real tmux, isolated socket `imux-ui-<uuid>`.
@Suite("pane zoom", .serialized, .tmux(.session))
@MainActor
struct PaneZoomTests {
    final class RecordingSink: TerminalSink {
        var fed: [UInt8] = []
        func feed(_ bytes: [UInt8]) { fed.append(contentsOf: bytes) }
        func resize(cols: Int, rows: Int) {}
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
            var env = ProcessInfo.processInfo.environment
            env["LANG"] = "en_US.UTF-8"
            env["LC_ALL"] = "en_US.UTF-8"
            process.environment = env
            let out = Pipe()
            let err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            // Read stdout clean before waitUntilExit, otherwise large output fills the pipe and deadlocks (same as TabFlowTests).
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw Failure(message: "tmux \(args.joined(separator: " ")) exit code "
                    + "\(process.terminationStatus)：\(String(decoding: errData, as: UTF8.self))")
            }
            return String(decoding: outData, as: UTF8.self)
        }

        struct Failure: Error, CustomStringConvertible {
            let message: String
            var description: String { message }
        }

        func kill() {
            let survivors = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux)
            if !survivors.isEmpty {
                FileHandle.standardError.write(Data(
                    "[PaneZoomTests] socket still has leftover processes: \(socket) \(survivors)\n".utf8))
            }
        }
    }

    private func windowLine(_ harness: Harness) throws -> TmuxWindowInfo {
        let line = try harness.cli(["list-windows", "-t", "z", "-F", TmuxWindowInfo.format])
            .trimmingCharacters(in: .newlines)
        return try #require(TmuxWindowInfo.parse(line))
    }

    @Test("the snapshot's window row carries the zoom flag; while zoomed the layout is still the full layout; a | in the name does not break parsing")
    func snapshotCarriesZoomFlag() throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "z", "-x", "100", "-y", "30"])
        try harness.cli(["split-window", "-h", "-t", "z"])
        try harness.cli(["rename-window", "-t", "z:0", "a|b"])

        let before = try windowLine(harness)
        #expect(before.isZoomed == false)
        #expect(before.name == "a|b")

        try harness.cli(["resize-pane", "-Z", "-t", "z:0.0"])
        let after = try windowLine(harness)
        #expect(after.isZoomed)
        #expect(after.name == "a|b")
        #expect(Self.paneCount(after.layout) == 2,
                "while zoomed window_layout is still the full pre-zoom layout (measured on tmux 3.6a, 3.8), got \(after.layout)")
    }

    /// How many panes are in the layout. Here it is queried by a one-shot command-line client, which since tmux 3.8 gives a JSON layout by default
    /// (`{"V":2,"L":{...}}`); the control mode iMux uses without setting `new-layouts` is still the classic format (measured on 3.8, 2026-10-22),
    /// so the product's `TmuxLayout.parse` is unaffected, and both are accepted here: the classic format uses the product's parser, JSON counts leaves (`"t":"p"`).
    private static func paneCount(_ layout: String) -> Int? {
        if let classic = TmuxLayout.parse(layout) { return classic.panes.count }
        guard let data = layout.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let node = root["L"] as? [String: Any] else { return nil }
        func leaves(_ node: [String: Any]) -> Int {
            if node["t"] as? String == "p" { return 1 }
            return (node["c"] as? [[String: Any]] ?? []).map(leaves).reduce(0, +)
        }
        return leaves(node)
    }

    /// Arrival assertions use polling (project convention: polling for arrival, a fixed window for absence).
    /// An arrival assertion returns as soon as the poll succeeds, so a wider cap only waits longer on real failures; 3 seconds is not enough under full parallel load (measured).
    private func waitUntil(_ bound: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: bound)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    private func zoomedFlag(_ harness: Harness) -> String {
        ((try? harness.cli(["display", "-p", "-t", "z:0", "#{window_zoomed_flag}"])) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Start a window with two panes left and right (after the split %1 is active), connect and view it.
    private func startOnTwoPanes(_ harness: Harness, zoomFirst: Bool = false) async throws -> IMuxSession {
        try harness.cli(["new-session", "-d", "-s", "z", "-x", "100", "-y", "30"])
        try harness.cli(["split-window", "-h", "-t", "z"])
        if zoomFirst { try harness.cli(["resize-pane", "-Z", "-t", "z:0.0"]) }
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        try await session.select(sessionID: sid)
        #expect(await waitUntil { session.paneGroup.paneIDs.count == 2 })
        return session
    }

    @Test("toggleZoom: tmux zooms and the group follows; pressing again restores, the covered controller is not swapped")
    func toggleZoomRoundTrip() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await startOnTwoPanes(harness)
        let group = session.paneGroup
        let focused = try #require(group.focusedPaneID)
        let other = try #require(group.paneIDs.first { $0 != focused })
        let hiddenController = group.controller(for: other)

        session.toggleZoom()
        // The polling condition looks only at the model: starting a tmux subprocess synchronously on the MainActor every 50ms would starve `applyLayout`.
        #expect(await waitUntil { group.zoomedPaneID == focused })
        #expect(zoomedFlag(harness) == "1")
        #expect(group.isHidden(other))

        session.toggleZoom()
        #expect(await waitUntil { group.zoomedPaneID == nil })
        #expect(zoomedFlag(harness) == "0")
        #expect(group.controller(for: other) === hiddenController, "restore must not rebuild the covered pane")
        session.invalidate()
        await session.shutdown()
    }

    @Test("zoom outside tmux: the group follows just the same, and the focus lands on the zoomed one")
    func externalZoomIsMirrored() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await startOnTwoPanes(harness)
        try harness.cli(["resize-pane", "-Z", "-t", "z:0.0"])
        #expect(await waitUntil { session.paneGroup.zoomedPaneID == "%0" })
        #expect(session.paneGroup.focusedPaneID == "%0")
        session.invalidate()
        await session.shutdown()
    }

    @Test("the window is already zoomed at startup: the rebuild lays out as zoomed (snapshot path)")
    func startsWhileZoomed() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await startOnTwoPanes(harness, zoomFirst: true)
        #expect(await waitUntil { session.paneGroup.zoomedPaneID == "%0" })
        #expect(session.paneGroup.isHidden("%1"))
        session.invalidate()
        await session.shutdown()
    }

    @Test("the covered pane is killed externally while zoomed: the group has only one left, and the zoom state follows tmux")
    func killHiddenPaneWhileZoomed() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await startOnTwoPanes(harness)
        let group = session.paneGroup
        let focused = try #require(group.focusedPaneID)
        let other = try #require(group.paneIDs.first { $0 != focused })
        session.toggleZoom()
        #expect(await waitUntil { group.zoomedPaneID == focused })

        try harness.cli(["kill-pane", "-t", other])
        #expect(await waitUntil { group.paneIDs == [focused] })
        // Wait for the model to reach the target, then query tmux once separately, without starting subprocesses inside the polling.
        #expect((group.zoomedPaneID != nil) == (zoomedFlag(harness) == "1"),
                "iMux's zoom state must be consistent with tmux")
        session.invalidate()
        await session.shutdown()
    }

    @Test("only one pane: toggleZoom neither zooms nor reports an error")
    func singlePaneToggleIsNoOp() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "z", "-x", "100", "-y", "30"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let sid = try #require(session.model.selectedSessionID)
        try await session.select(sessionID: sid)
        session.toggleZoom()
        // "Did not happen" is an absence assertion → a fixed observation window. Only the result is verified (not zoomed, no notice):
        // with a single pane tmux's window_zoom silently returns anyway, so it cannot be told here whether the command was sent.
        try await Task.sleep(for: .milliseconds(400))
        #expect(zoomedFlag(harness) == "0")
        #expect(session.model.notice == nil)
        session.invalidate()
        await session.shutdown()
    }

    @Test("moving focus with arrow keys while zoomed: tmux restores on the spot, the focus lands on the neighbor")
    func moveFocusLeavesZoom() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await startOnTwoPanes(harness)
        let group = session.paneGroup
        session.toggleZoom()                       // zoom %1 (it is the focus after the split)
        #expect(await waitUntil { group.zoomedPaneID == "%1" })

        let next = try #require(group.moveFocus(.left))
        session.leaveZoom(focusing: next)
        #expect(await waitUntil { group.zoomedPaneID == nil })
        #expect(zoomedFlag(harness) == "0")
        #expect(group.focusedPaneID == next)
        session.invalidate()
        await session.shutdown()
    }

    @Test("a port jump to the covered pane while zoomed: tmux restores on the spot, and both the focus and tmux's active pane land on the target")
    func jumpToHiddenPaneLeavesZoom() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = try await startOnTwoPanes(harness)
        let group = session.paneGroup
        session.toggleZoom()                       // zoom %1 (it is the focus after the split)
        #expect(await waitUntil { group.zoomedPaneID == "%1" })
        #expect(group.isHidden("%0"))

        let windowID = try #require(session.model.snapshot?.pane("%0")?.windowID)
        // No window passed: the keyboard focus half is unrelated to zoom, see the comment on `jump(to:in:)` for the reason.
        await session.performJump(windowID: windowID, paneID: "%0", in: nil)
        #expect(await waitUntil { group.zoomedPaneID == nil })
        #expect(zoomedFlag(harness) == "0")
        #expect(group.focusedPaneID == "%0")
        let active = try harness.cli(["display", "-p", "-t", "z:0", "#{pane_id}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(active == "%0")
        session.invalidate()
        await session.shutdown()
    }
}
