import Darwin
import Foundation

/// Cleanup of the tmux sockets used by tests.
///
/// Why it exists: tests never really **owned** the `-CC` client process. The old cleanup relied on a cascade
/// — `kill-server` → server exits → PTY gets EOF → pump → `handleExit()` →
/// `transport.terminate()` → SIGTERM. Every link of the cascade is asynchronous and ownerless, and a break at any
/// point goes unnoticed by the cleanup: its only probe is whether the output of `list-sessions` contains `$`,
/// while a server that is **alive but has no session** returns "exit code 0 + empty output", which is
/// read as "already dead". So the cleanup deleted the socket file and left, the client still attached,
/// and the server refusing to exit because it still had a client; the two processes hung on to PID 1 after the test process exited
/// and lived on. 53 piled up over two days.
///
/// Here the criterion is replaced: **the process table is the authority**, not tmux's answers. The socket file may long be
/// gone (that is exactly the product of the bug above), but the processes are still there — only scanning argv can see them.
public enum TmuxSocketReaper {

    /// Only allowed to clean up sockets the tests created themselves.
    ///
    /// The user's real sessions run on the **default socket**, fully isolated from `-L imux-*`. This precondition
    /// assertion is the only safety boundary of this type: the match string always carries `-L <socket>`, and the pattern
    /// "kill tmux by executable name" never appears.
    static let requiredPrefix = "imux-"

    /// Processes still alive on the socket (both server and client count).
    ///
    /// Read the argv from `ps` directly, without going through a shell — saves a grep process that would match itself.
    public static func processes(onSocket socket: String) -> [pid_t] {
        precondition(socket.hasPrefix(requiredPrefix),
                     "Refusing to scan a non-test socket: \(socket)")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,state=,command="]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let needle = "-L \(socket)"
        let mine = getpid()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            // `-L imux-ui-AB12` must not prefix-match `-L imux-ui-AB1234`: the following must be
            // a space or end of line.
            guard let hit = line.range(of: needle) else { return nil }
            let after = line[hit.upperBound...]
            guard after.isEmpty || after.hasPrefix(" ") else { return nil }
            let fields = line.drop { $0 == " " }.split(separator: " ", maxSplits: 2)
            guard fields.count == 3, let pid = pid_t(fields[0]), pid != mine else { return nil }
            // A zombie does not count as "still alive". After SIGKILL the child first becomes Z and waits for the parent (here the Foundation
            // Process reaper thread in the test process) to collect it — during that time
            // `kill(pid, 0)` still returns 0. Counting Z as leftover would make the cleanup think it failed,
            // and so not delete the socket file: that is how 22 tests ended up leaving 6 extra files.
            guard !fields[1].hasPrefix("Z") else { return nil }
            return pid
        }
    }

    /// Tear down everything on the socket, and return the processes that are **still alive** (empty array = clean).
    ///
    /// Three-stage escalation: `kill-server` → SIGTERM → SIGKILL, each stage judged by the process table.
    /// `kill-server` alone is not enough — measured: a `-CC` client spawned by `PTYTransport` and still attached
    /// can withstand it (criterion in `HarnessTeardownTests`), and the server refuses to exit
    /// because it still has a client, so the two hang on together. SIGTERM is enough to collect them
    /// (SIGKILL is only the safety net), provided it is **actually sent** — the old cleanup never sent it.
    ///
    /// The socket file is deleted only after confirming nothing is left: the reverse would orphan a server that can neither be connected to nor exit
    /// permanently, which is exactly how this bug piled up 53 processes.
    @discardableResult
    public static func reap(socket: String, tmuxPath: String) -> [pid_t] {
        precondition(socket.hasPrefix(requiredPrefix), "Refusing to clean up a non-test socket: \(socket)")
        _ = try? runTmux(["kill-server"], socket: socket, tmuxPath: tmuxPath)

        // No grace period for `kill-server`: either it has cleaned up completely (the scan below is empty),
        // or it faces a client that withstands it — waiting longer will not change that. SIGTERM is also a graceful
        // signal, so sending it early loses nothing, while waiting half a second per leftover socket adds up to tens of seconds over the whole run.
        let attached = processes(onSocket: socket)
        if attached.isEmpty { return finish(socket, survivors: []) }
        signal(attached, SIGTERM)
        if waitUntilQuiet(socket, timeout: 1.0) { return finish(socket, survivors: []) }

        signal(processes(onSocket: socket), SIGKILL)
        _ = waitUntilQuiet(socket, timeout: 1.0)
        return finish(socket, survivors: processes(onSocket: socket))
    }

    private static func finish(_ socket: String, survivors: [pid_t]) -> [pid_t] {
        if survivors.isEmpty { removeSocketFile(socket) }
        return survivors
    }

    private static func signal(_ pids: [pid_t], _ sig: Int32) {
        for pid in pids { kill(pid, sig) }
    }

    /// Poll the process table until nothing is left on the socket. When things go well it returns after a single scan.
    private static func waitUntilQuiet(_ socket: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if processes(onSocket: socket).isEmpty { return true }
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.03)
        }
    }

    static func removeSocketFile(_ socket: String) {
        try? FileManager.default.removeItem(
            atPath: "/private/tmp/tmux-\(getuid())/\(socket)")
    }

    @discardableResult
    static func runTmux(_ args: [String], socket: String, tmuxPath: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmuxPath)
        process.arguments = ["-L", socket] + args
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
