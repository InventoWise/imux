import Foundation
import TmuxTestSupport
@testable import TmuxCore

/// Every integration test owns its own tmux socket.
/// Never use the default server — the user's real Claude Code sessions run on it.
final class TmuxHarness {
    let socketName: String
    let tmuxPath: String
    private(set) var sessionName: String = "spike"

    init(tmuxPath: String? = nil) throws {
        self.socketName = "imux-spike-\(UUID().uuidString.prefix(8))"
        self.tmuxPath = try tmuxPath ?? TmuxDiscovery.find().path
    }

    enum Failure: Error, CustomStringConvertible {
        case command(args: [String], status: Int32, stderr: String)
        var description: String {
            guard case .command(let args, let status, let stderr) = self else { return "" }
            return "tmux \(args.joined(separator: " ")) exit code \(status): \(stderr)"
        }
    }

    /// Throws on non-zero exit, and carries stderr out separately.
    ///
    /// The old implementation merged stderr into stdout and never looked at `terminationStatus`: a failing
    /// setup command (`new-window -t <session>` exits 1 with
    /// "index N in use" when no client is attached) would quietly do nothing, and the caller would carry on with a broken precondition,
    /// finally crashing the whole test process at some index. A harness that swallows exit codes is a trap every future
    /// test would step into.
    /// Callers that need to "allow failure" (`kill()`, `isServerAlive`) use `try?` themselves.
    @discardableResult
    func cli(_ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tmuxPath)
        p.arguments = ["-L", socketName] + args
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        // // Read stdout clean first and then waitUntilExit, otherwise large output filling the pipe deadlocks.
        // // The mirror deadlock boundary on the stderr side is in the comment of `Harness.cli` in `IMuxUITests/EpisodeTests.swift`
        // // (the same shape, the same trade-off).
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw Failure.command(
                args: args, status: p.terminationStatus,
                stderr: String(decoding: errData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(decoding: outData, as: UTF8.self)
    }

    func makeSession(name: String = "spike", cols: Int = 80, rows: Int = 24) throws {
        sessionName = name
        try cli(["new-session", "-d", "-s", name, "-x", "\(cols)", "-y", "\(rows)"])
    }

    /// Cleanup goes by the **process table**, not by tmux's replies.
    ///
    /// The old implementation only sent `kill-server`, and then judged liveness by "whether the output of `list-sessions` contains `$`".
    /// Neither holds: a still-attached `-CC` client can withstand `kill-server`,
    /// and a server that is alive but has no session answers "exit code 0 + empty output", which would be read as
    /// dead — so cleanup deleted the socket file and left, orphaning two processes permanently.
    /// The full chain of evidence is in `TmuxSocketReaper`.
    func kill() {
        let survivors = TmuxSocketReaper.reap(socket: socketName, tmuxPath: tmuxPath)
        if !survivors.isEmpty {
            FileHandle.standardError.write(Data(
                "[TmuxHarness] socket still has leftover processes: \(socketName) \(survivors)\n".utf8))
        }
    }

    deinit { kill() }
}
