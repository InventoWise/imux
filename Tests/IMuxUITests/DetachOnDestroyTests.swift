import Foundation
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

/// Typing `exit` in any terminal must not take the whole control connection with it.
///
/// tmux's `detach-on-destroy` defaults to `on`: when the session a client is attached to is destroyed,
/// the client exits with it. iMux keeps only **one** control connection and follows the focus via `switch-client`,
/// so when the user types `exit` in any terminal, as long as that is the last pane of the currently attached session,
/// the whole UI turns into "connection lost".
///
/// This group verifies end to end that `IMuxSession` turns it off after connecting and changes it back on exit — and that when the process
/// does **not exit normally** (crash, force kill, memory reclaimed by the system), the original-value marker on the server restores it.
@Suite(.tmux(.session))
@MainActor
struct DetachOnDestroyTests {
    /// Every integration test file in this repo carries its own copy (same-named nested type) — we do the same here,
    /// and do not touch those files that a neighboring session is editing just for sharing.
    final class RecordingSink: TerminalSink {
        var fed: [UInt8] = []
        func feed(_ bytes: [UInt8]) { fed.append(contentsOf: bytes) }
        func resize(cols: Int, rows: Int) {}
    }

    struct Harness {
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
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            _ = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: outData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// Teardown is judged **by the process table**: `kill-server` can kill the server but not the still-attached
        /// `-CC` client process — which is exactly why this repo accumulated 53 orphans and dragged the test suite into hanging
        /// (8 seconds when run in isolation → hung >600 seconds).
        ///
        /// **This is a self-contained minimal version.** A full `TmuxSocketReaper` is being made in a neighboring
        /// session (with the evidence chain and regression tests); once it lands this should switch over; it does not depend on it now
        /// so that this file can build independently and not dangle on an uncommitted change.
        func kill() {
            _ = try? cli(["kill-server"])
            let pkill = Process()
            pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            // The pattern carries `-L <socket>`: it must never be a bare `pkill tmux`, which would kill the user's real tmux.
            pkill.arguments = ["-f", "tmux -L \(socket)"]
            try? pkill.run()
            pkill.waitUntilExit()
        }
    }

    private func option(_ harness: Harness) throws -> String {
        try harness.cli(["show-options", "-gv", "detach-on-destroy"])
    }

    /// **This is the point of the whole group.** Kill the session currently attached (equivalent to typing `exit` in its last
    /// pane), and the control connection must survive.
    @Test("kill the currently attached session, the control connection does not drop")
    func killingAttachedSessionKeepsConnectionAlive() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "alpha", "-x", "80", "-y", "24"])
        try harness.cli(["new-session", "-d", "-s", "beta", "-x", "80", "-y", "24"])
        #expect(try option(harness) == "on", "premise: on this server it is on originally")

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()

        #expect(try option(harness) == "off", "it should be turned off after connecting")

        // Kill the one we are **attached to** — closing the last pane via `exit` takes exactly this path.
        let attached = try #require(session.attachedSessionID)
        let name = try #require(session.model.sessions.first { $0.sessionID == attached }?.name)
        try harness.cli(["kill-session", "-t", name])
        try await Task.sleep(for: .milliseconds(800))

        // Criterion for the connection still being alive: we can still get a fresh snapshot through it, and it contains the surviving session.
        await session.refreshSnapshot()
        let survivor = name == "alpha" ? "beta" : "alpha"
        #expect(session.model.sessions.contains { $0.name == survivor },
                "The connection dropped after killing the attached session — `exit` would turn the whole UI into \"connection lost\"")

        await session.shutdown()
    }

    /// The full lifecycle of one connection: connect → disconnect → exit cleanup. It was three tests (connect leaves the marker,
    /// disconnect does not restore, exit cleanup restores by the marker), each step's premise being exactly the previous step's result, merged into one;
    /// this is the regression of the CLAUDE.md invariants (`@imux_detach_on_destroy`, disconnect must not wait for the server's reply),
    /// and not one of the three tests' assertions is lost.
    ///
    /// 1. **Connect**: turn it off, and before changing, record the original value on the **server**. If it were only in memory,
    ///    once the process does not exit normally (crash, force kill, memory reclaimed by the system), nobody would know the original value,
    ///    and the server would stay at `off` forever.
    /// 2. **Disconnect neither restores nor clears the marker**; only exit cleanup (`DetachOnDestroy.restoreMarked`) changes it.
    ///    The disconnect flow must not wait for the server's reply: a frozen (SIGSTOP) server never replies, and that one
    ///    `await` would hang the disconnect flow — the state never reaches "disconnected", and the reconnect entry never appears.
    ///    `ReconnectTests.frozenServerIsDetectedByCommandTimeout` hung for 10 minutes exactly this way.
    ///    There is no connection to protect on disconnect anyway; the original value stays in the marker on the server, and exit cleanup restores from it.
    /// 3. **Exit cleanup**: `applicationWillTerminate` is synchronous and everything about the control client is
    ///    async, so exit goes through a synchronous subprocess (`DetachOnDestroy.terminationCleanup`),
    ///    restores the original value by the marker and clears the marker.
    @Test("lifecycle: connect turns it off and leaves the original-value marker, disconnect does not restore, exit cleanup restores by the marker and clears it")
    func lifecycleMarksOnStartKeepsOnDisconnectRestoresOnTermination() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "alpha", "-x", "80", "-y", "24"])
        let original = try option(harness)

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        // 1. Connect
        #expect(try option(harness) == "off", "premise: it is off after connecting")
        #expect(try marker(harness) == original,
                "no original-value marker on the server — when the process does not exit normally, the original value is lost")

        // 2. Disconnect
        await session.shutdown()
        try await Task.sleep(for: .milliseconds(300))
        #expect(try option(harness) == "off", "restored on disconnect — the disconnect flow is waiting for the server's reply")
        #expect(try marker(harness) == original, "disconnect cleared the marker — exit cleanup would not know the original value")

        // 3. Exit cleanup
        DetachOnDestroy.restoreMarked(tmuxPath: harness.tmux, socketName: harness.socket)
        #expect(try option(harness) == original, "exit cleanup did not restore the original value")
        #expect(try marker(harness).isEmpty, "the marker was not cleared after exit cleanup")
    }

    /// When the user has already set it to `off` we **must not record "to be restored"** — otherwise on exit we would
    /// change it to... `off`, which looks harmless, but the criterion would slide from "did we change it" to "did we try".
    @Test("already off originally: leave it alone, and do not register a restore")
    func leavesAlreadyOffAlone() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "alpha", "-x", "80", "-y", "24"])
        try harness.cli(["set-option", "-g", "detach-on-destroy", "off"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        #expect(try option(harness) == "off")
        #expect(try marker(harness).isEmpty, "already off originally: no marker should be left — the marker means \"we changed this\"")

        DetachOnDestroy.restoreMarked(tmuxPath: harness.tmux, socketName: harness.socket)
        #expect(try option(harness) == "off", "it was off to begin with, and should still be off after exit cleanup")
        await session.shutdown()
    }

    // MARK: - Original-value marker: it does not matter how the process vanished

    private func marker(_ harness: Harness) throws -> String {
        try harness.cli(["show-options", "-gqv", DetachOnDestroy.marker])
    }

    /// The previous process changed it and vanished before changing it back: the server keeps `off` and the marker.
    /// The "current value" read this time is `off`, which **must not** be taken as the user's own setting — the original value is whatever the marker says.
    @Test("the previous process vanished without changing it back: this exit restores the original value from the marker on the server")
    func restoresFromMarkerLeftByPreviousProcess() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "alpha", "-x", "80", "-y", "24"])
        try harness.cli(["set-option", "-g", DetachOnDestroy.marker, "on"])
        try harness.cli(["set-option", "-g", "detach-on-destroy", "off"])

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        #expect(try option(harness) == "off", "premise: still off while connected")

        DetachOnDestroy.restoreMarked(tmuxPath: harness.tmux, socketName: harness.socket)
        #expect(try option(harness) == "on",
                "the original value left by the previous process was not restored — the server would stay at off")
        #expect(try marker(harness).isEmpty, "the marker was not cleared after restoring")
        await session.shutdown()
    }

    /// Moved from `WindowPinTests`: returning old pins is a promise the spec keeps (only those carrying the `@imux_pinned`
    /// marker are returned), and this real-tmux end-to-end case is its only acceptance, so it stays here.
    /// "Do not touch the ones the user pinned themselves" holds only **after** the one-time migration (`migrateManualSizes`) has run:
    /// here the migration marker is written first, simulating the second and later launches of an existing user.
    @Test("startup self-heal: removes the pins left by the old version, and after the migration has run does not touch the ones the user pinned themselves")
    func healsStalePinsButNotTheUsers() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "pin", "-x", "200", "-y", "50"])
        try harness.cli(["new-window", "-t", "pin"])
        try harness.cli(["set", "-g", WindowPinning.sizeMigrationMarker, "1"])
        let windows = try harness.cli(["list-windows", "-t", "pin", "-F", "#{window_id}"])
            .split(separator: "\n").map(String.init)
        func size(_ id: String) throws -> String {
            try harness.cli(["display", "-p", "-t", id, "#{window_width}x#{window_height}"])
        }

        // Left by the old version: pinned + carries the marker.
        try harness.cli(["resize-window", "-t", windows[0], "-x", "70", "-y", "18"])
        try harness.cli(["set", "-w", "-t", windows[0], WindowPinning.marker, "1"])
        // Pinned by the user themselves: pinned, no marker.
        try harness.cli(["resize-window", "-t", windows[1], "-x", "66", "-y", "16"])
        try #require(try size(windows[0]) == "70x18")

        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()

        // Unpin = cancel the window-level manual, without resizing on the spot: it is not on screen, and is recomputed only when viewed, by the
        // size iMux reports (`refresh-client -C` applies only to the episode group).
        #expect(try harness.cli(["show", "-wv", "-t", windows[0], "window-size"])
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "the marked one should be released, and must not leave a window-level manual (resize-window would)")
        #expect(try harness.cli(["show", "-wv", "-t", windows[0], WindowPinning.marker])
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "the marker was not cleared")
        #expect(try size(windows[1]) == "66x16", "after the migration has run, not a finger may be laid on the unmarked ones")
        session.invalidate()
        await session.shutdown()
    }

    /// 2026-10-16 user's server: the window-level `manual` left by the old version had no marker, and all 10 windows were stuck at 80x24.
    @Test("one-time migration: the first connection cancels all window-level window-size and records a marker, later ones do not migrate again")
    func migratesManualSizesOnce() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        try harness.cli(["new-session", "-d", "-s", "m", "-x", "200", "-y", "50"])
        let window = try harness.cli(["list-windows", "-t", "m", "-F", "#{window_id}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        func manual() throws -> Bool {
            try harness.cli(["show", "-wv", "-t", window, "window-size"])
                .trimmingCharacters(in: .whitespacesAndNewlines) == "manual"
        }
        try harness.cli(["resize-window", "-t", window, "-x", "70", "-y", "18"])
        try #require(try manual())

        let first = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        first.bind(sink: RecordingSink())
        try await first.start()
        #expect(try !manual(), "an unmarked manual must be cancelled in the first migration too")
        #expect(try harness.cli(["show", "-gv", WindowPinning.sizeMigrationMarker])
                    .trimmingCharacters(in: .whitespacesAndNewlines) == "1")
        first.invalidate()
        await first.shutdown()

        // After the migration the user pins again: the second connection no longer touches it.
        try harness.cli(["resize-window", "-t", window, "-x", "66", "-y", "16"])
        let second = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        second.bind(sink: RecordingSink())
        try await second.start()
        #expect(try manual(), "the migration runs only once")
        second.invalidate()
        await second.shutdown()
    }
}
