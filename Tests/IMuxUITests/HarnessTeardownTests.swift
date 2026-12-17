import Darwin
import Foundation
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender
@testable import TmuxTestSupport

/// Teardown criterion: **after the run, not a single process may remain on the socket**.
///
/// Without this criterion before, the leak was invisible — tests all green, processes accumulating in the background by the day,
/// until 53 `tmux -L imux-ui-*` pushed the machine so that `TabFlowTests` went from 8 seconds to 600 seconds
/// and hung. Whether teardown is correct must be decided by a test, not by `ps` afterwards.
@Suite("harness teardown", .serialized, .tmux(.session))
struct HarnessTeardownTests {

    /// Build a "server + attached -CC client", the same shape as the app's connection.
    private func makeLiveSocket() async throws -> (socket: String, tmux: String) {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux = try TmuxDiscovery.find().path
        try TmuxSocketReaper.runTmux(
            ["new-session", "-d", "-s", "two", "-x", "80", "-y", "24"],
            socket: socket, tmuxPath: tmux)
        let transport = PTYTransport()
        try await transport.start(
            executable: tmux,
            arguments: ["-L", socket, "-CC", "attach-session", "-t", "two"])
        // Wait until the client has really attached, otherwise what is tested is an empty shell not yet connected.
        // Must break as soon as it is in place: `for _ in 0..<40 where ...` would run all 40 iterations,
        // each forking a `ps`, which alone is ten-odd seconds.
        for _ in 0..<40 {
            if TmuxSocketReaper.processes(onSocket: socket).count >= 2 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        return (socket, tmux)
    }

    /// Backstop: when the criterion fails, do not leave the leak to the next test.
    private func forceCleanup(_ socket: String) {
        for pid in TmuxSocketReaper.processes(onSocket: socket) { kill(pid, SIGKILL) }
        TmuxSocketReaper.removeSocketFile(socket)
    }

    @Test("no leftover processes on the socket after teardown")
    func reapLeavesNothingBehind() async throws {
        let (socket, tmux) = try await makeLiveSocket()
        defer { forceCleanup(socket) }
        #expect(TmuxSocketReaper.processes(onSocket: socket).count >= 2,
                "premise did not hold: there should be a server and a -CC client on the socket")

        let survivors = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux)

        #expect(survivors.isEmpty, "processes remain after teardown: \(survivors)")
        #expect(TmuxSocketReaper.processes(onSocket: socket).isEmpty)
    }

    /// The socket file is gone first while the process is still alive — the orphan state that the old teardown **created**.
    ///
    /// The old probe read a server that was "alive but has no session" as dead, and so deleted the socket file and
    /// left; after that nobody could connect to that server again, and `kill-server` would only report
    /// "No such file or directory". Teardown must be able to collect them from the process table.
    @Test("teardown can still clean up the processes when the socket file has disappeared")
    func reapHandlesUnreachableServer() async throws {
        let (socket, tmux) = try await makeLiveSocket()
        defer { forceCleanup(socket) }
        TmuxSocketReaper.removeSocketFile(socket)
        #expect(!TmuxSocketReaper.processes(onSocket: socket).isEmpty,
                "premise did not hold: the process should still be there after the socket file is deleted")

        let survivors = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux)

        #expect(survivors.isEmpty, "teardown could not collect them when the socket is unreachable: \(survivors)")
    }
}
