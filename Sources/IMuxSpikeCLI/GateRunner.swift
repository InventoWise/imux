import Darwin
import Foundation
import TmuxCore
import TmuxRender

enum GateRunner {
    /// PID and socket path of the soak server, see `serverIdentity`.
    private typealias SoakServer = (pid: pid_t, socketPath: String)

    /// Continuous output load, sampled by scripts/soak.sh.
    ///
    /// There is only one way to clean up: the `defer` below (kill-server, delete the socket file, delete the temp directory).
    /// SIGTERM / SIGINT become cancellation via `cancelOnTermination` and reach it as well;
    /// the cases that cannot reach it (SIGKILL, crash) are covered by the load's own time limit.
    @MainActor
    static func soak(minutes: Int) async throws {
        let install = try TmuxDiscovery.find()
        let socket = "imux-spike-soak-\(UUID().uuidString.prefix(8))"
        let zdotdir = try makeIsolatedZDOTDIR()
        var server: SoakServer?
        defer {
            _ = try? shell(install.path, ["-L", socket, "kill-server"])
            if let server { removeSocketFileAfterExit(server) }
            // The shell writes its history only on receiving SIGHUP, possibly after this directory is deleted: then the write simply fails
            // and nothing lands in the developer's files.
            try? FileManager.default.removeItem(at: zdotdir)
        }

        var environment = ProcessInfo.processInfo.environment
        environment["ZDOTDIR"] = zdotdir.path
        _ = try shell(install.path, ["-L", socket, "new-session", "-d", "-s", "soak",
                                     "-x", "80", "-y", "24"], environment: environment)
        server = serverIdentity(tmux: install.path, socket: socket)
        let client = TmuxControlClient(config: .init(
            tmuxPath: install.path, socketName: socket, sessionName: "soak",
            rows: 24, cols: 80))
        try await client.connect()

        let session = PaneTerminalSession(paneID: "%0", cols: 80, rows: 24)
        let controller = FlowController(client: client)
        await controller.setResync { pane in
            let snapshot = try await TmuxSnapshot.fetch(using: client)
            if let info = snapshot.pane(pane) {
                try await PaneStateRestorer.restore(pane: info, into: session, using: client)
            }
        }
        try await controller.enable(pauseAfterSeconds: 1)

        let pump = Task {
            for await message in client.events {
                try? await controller.handle(message)
                switch message {
                case .output(let p, let bytes) where p == "%0",
                     .extendedOutput(let p, _, let bytes) where p == "%0":
                    session.feed(bytes)
                default:
                    break
                }
            }
        }
        defer { pump.cancel() }

        // The load carries its own time limit: 60 seconds more than the intended run time; at that point the loop stops by itself and the shell exits,
        // and once the pane and session end the server exits too. When the spike is SIGKILLed or crashes and cannot reach the cleanup above,
        // this is the only safety net — `while true` would keep printing in that case (2026-09-18
        // measured: 5 seconds after `scripts/soak.sh 1` exited, `date` was still printing in an orphan server with ppid 1).
        // SECONDS counts from when the shell in the pane started; both zsh and bash have it.
        let loadBound = minutes * 60 + 60
        _ = try await client.run(TmuxInput.textCommand(
            "while (( SECONDS < \(loadBound) )); do date; done; exit", pane: "%0"))
        _ = try await client.run(TmuxInput.keyCommand(.enter, pane: "%0"))

        // Sleep the full N minutes; woken early if cancelled by `cancelOnTermination`, then cleanup proceeds as usual.
        try? await Task.sleep(for: .seconds(minutes * 60))
        await client.disconnect()
    }

    /// Cancel `task` on SIGTERM / SIGINT instead of letting the default action kill the process outright.
    ///
    /// When scripts/soak.sh exits, the EXIT trap sends SIGTERM; Ctrl-C sends SIGINT. The default action skips
    /// the `defer` of `soak`, and the tmux server plus the load in the pane become orphans: the spike's sleep only starts counting after the startup
    /// overhead, so it ends later than the script's sampling loop, and the trap gets ahead of its cleanup (2026-09-18
    /// measured, `scripts/soak.sh 1`).
    ///
    /// The returned source must be held until the task ends; once released it stops listening.
    static func cancelOnTermination(_ task: Task<Void, any Error>) -> [any DispatchSourceSignal] {
        [SIGTERM, SIGINT].map { signo in
            // Ignore first, otherwise the default action kills the process before the dispatch source takes over. Child processes spawned afterwards
            // inherit this SIG_IGN; measured: kill-server and disconnect still work (2026-09-18,
            // one run each of the scripts/soak.sh reproduction and a direct SIGINT, no leftovers).
            signal(signo, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signo, queue: .main)
            source.setEventHandler { task.cancel() }
            source.resume()
            return source
        }
    }

    /// Interactive mode: connect the local keyboard to a tmux pane so a person can actually use it.
    @MainActor
    static func attach(sessionName: String) async throws {
        let install = try TmuxDiscovery.find()
        let client = TmuxControlClient(config: .init(
            tmuxPath: install.path, socketName: "default", sessionName: sessionName,
            rows: 40, cols: 120))
        try await client.connect()

        let snapshot = try await TmuxSnapshot.fetch(using: client)
        // Must filter by the attached session. list-panes -a returns the panes of **all** sessions,
        // and taking "the first active one" directly would grab someone else's screen across sessions.
        guard let session0 = snapshot.sessions.first(where: { $0.name == sessionName }) else {
            print("session not found: \(sessionName)")
            return
        }
        let windows = snapshot.windows(inSession: session0.sessionID)
        let targetWindow = windows.first(where: { $0.isActive }) ?? windows.first
        guard let windowID = targetWindow?.windowID else {
            print("session \(sessionName) has no window")
            return
        }
        let panes = snapshot.panes(inWindow: windowID)
        guard let paneInfo = panes.first(where: { $0.isActive }) ?? panes.first else {
            print("session \(sessionName) has no pane")
            return
        }

        let session = PaneTerminalSession(paneID: paneInfo.paneID,
                                          cols: paneInfo.width, rows: paneInfo.height)
        try await PaneStateRestorer.restore(pane: paneInfo, into: session, using: client)
        print("\u{1B}[2J\u{1B}[H" + session.snapshot.plainText)
        print("\n--- attached to \(paneInfo.paneID); input is forwarded as-is, Ctrl-] to quit ---")

        let pump = Task {
            for await message in client.events {
                switch message {
                case .output(let p, let bytes) where p == paneInfo.paneID,
                     .extendedOutput(let p, _, let bytes) where p == paneInfo.paneID:
                    FileHandle.standardOutput.write(Data(bytes))
                default:
                    break
                }
            }
        }
        defer { pump.cancel() }

        // In raw mode there is no line discipline, so we must read byte by byte — readLine() cannot be used:
        // the line buffering it relies on is exactly what cfmakeraw turns off.
        // stdin may not be a tty (fed by a pipe, or running in CI). In that case there is no termios
        // to set and we simply read bytes — that must not crash.
        let stdinFD = FileHandle.standardInput.fileDescriptor
        let stdinIsTTY = isatty(stdinFD) == 1
        var saved = termios()
        if stdinIsTTY {
            tcgetattr(stdinFD, &saved)
            try PTY.makeRaw(fd: stdinFD)
        }
        defer { if stdinIsTTY { tcsetattr(stdinFD, TCSANOW, &saved) } }   // restore the user's terminal

        var buffer = [UInt8](repeating: 0, count: 1024)
        loop: while true {
            let n = read(stdinFD, &buffer, buffer.count)
            guard n > 0 else { break }
            for byte in buffer[0..<n] where byte == 0x1D { break loop }   // Ctrl-]

            // Control characters go through the named-key channel (so tmux encodes them per the pane's current mode),
            // other bytes are forwarded as-is in UTF-8 hex.
            if n == 1, buffer[0] == 0x0D {
                _ = try await client.run(TmuxInput.keyCommand(.enter, pane: paneInfo.paneID))
            } else if n == 1, buffer[0] == 0x03 {
                _ = try await client.run(TmuxInput.keyCommand(.control("c"), pane: paneInfo.paneID))
            } else {
                _ = try await client.run(
                    TmuxInput.rawCommand(Array(buffer[0..<n]), pane: paneInfo.paneID))
            }
        }
        await client.disconnect()
    }

    /// ZDOTDIR for the shell in the soak server: a newly created empty directory.
    ///
    /// The pane runs the developer's login zsh. It keeps executed commands in memory, and when `kill-server` makes it
    /// exit on SIGHUP it appends them to `${ZDOTDIR:-$HOME}/.zsh_history` — `/etc/zshrc:16`
    /// unconditionally assigns that value to HISTFILE, so setting HISTFILE in the environment is useless; only changing ZDOTDIR works.
    /// Without isolation, every soak run adds one `while true; do date; done` line to the developer's history,
    /// and `SAVEHIST=1000` (`/etc/zshrc:18`) means it pushes out one real command. Measured 2026-09-18
    /// (1 minute per run): before the change, with a ZDOTDIR shim in the environment to catch the write, this line appeared in the shim's
    /// `.zsh_history`; after the change, the count of this line in the developer's history went 0 → 0.
    ///
    /// Applied only to the one spawn that starts the server, not made process-wide: the login-shell probe of `TmuxDiscovery`
    /// still relies on the developer's `~/.zprofile` to find tmux in non-standard locations. The directory is empty, so the zsh
    /// in the pane does not read the developer's dotfiles; PATH is inherited from this process, and `date` is still found.
    /// On the test side the same thing is done by `TestShellIsolation` (a C constructor).
    private static func makeIsolatedZDOTDIR() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("imux-spike-zdotdir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// PID and socket path of the soak server; at cleanup, first confirm it really exited, then delete the socket file.
    ///
    /// tmux does not delete its own socket file on exit: measured 2026-09-18, a soak that runs kill-server to completion
    /// also leaves a 0-byte dead file, one more per run. Ask tmux for the path (it depends on TMUX_TMPDIR),
    /// do not build it yourself; the path goes in the last field, with a limited number of splits.
    private static func serverIdentity(tmux: String, socket: String) -> SoakServer? {
        guard let out = try? shell(tmux, ["-L", socket, "display-message", "-p", "-t", "soak",
                                          "#{pid} #{socket_path}"]) else { return nil }
        let fields = out.trimmingCharacters(in: .newlines).split(separator: " ", maxSplits: 1)
        guard fields.count == 2, let pid = pid_t(fields[0]) else { return nil }
        return (pid, String(fields[1]))
    }

    /// Delete the socket file only after the server process is gone. The reverse order would orphan a still-living server permanently —
    /// it cannot be connected to and never exits (the type comment of `TmuxSocketReaper` has the same lesson). If it has not exited after 3 seconds,
    /// do not delete; leave it for a person to investigate.
    private static func removeSocketFileAfterExit(_ server: SoakServer) {
        let deadline = Date().addingTimeInterval(3)
        while kill(server.pid, 0) == 0 {
            guard Date() < deadline else { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        unlink(server.socketPath)
    }

    /// - Parameter environment: `nil` = inherit this process's. To change it, pass a complete copy —
    ///   `Process.environment` overrides rather than merges.
    private static func shell(_ executable: String, _ args: [String],
                              environment: [String: String]? = nil) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        if let environment { p.environment = environment }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}
