import Darwin
import Foundation
import Testing
@testable import TmuxCore
@testable import TmuxTestSupport

/// A shell in a test pane must not write the developer's real `~/.zsh_history`.
///
/// The incident (2026-09-17): of the 1009 lines in the developer's `~/.zsh_history`, 814 were commands typed by tests
/// (counted one by one from the commands actually typed into panes under `Tests/`); macOS's `SAVEHIST=1000`
/// (`/etc/zshrc:18`) means every line a test writes pushes one real command out of the history.
///
/// Mechanism (measured on an isolated socket): the pane runs a login zsh with all history options at their defaults:
/// `APPEND_HISTORY` on, `INC_APPEND_HISTORY` / `SHARE_HISTORY` off, so typed commands
/// stay only in memory: 1.5 seconds after typing the file still has 0 lines, and they appear only after `kill-server`. Teardown makes the shell
/// receive SIGHUP and exit, at which point it appends the **executed** commands to `${ZDOTDIR:-$HOME}/.zsh_history`
/// (`/etc/zshrc:16`, an unconditional assignment, so setting `HISTFILE` in the environment does not help).
///
/// Isolation is done by `TestShellIsolation` when the test process loads; this test verifies it from the outside: have the shell in the pane
/// report its own `$HISTFILE`, type a command with a random marker, tear down the way the harness does,
/// then look at where the marker landed.
@Suite("History isolation of test shells", .tmux(.shell))
struct ShellHistoryIsolationTests {

    /// A harness starts the server in two ways, and both must carry the isolation: without setting `environment` (implicitly inheriting
    /// the test process's environment, as in `EpisodeTests.Harness` and `TmuxSocketReaper.runTmux`), or
    /// copying `ProcessInfo.processInfo.environment` and then changing LANG (as in
    /// `GroupMembershipTests.Harness`).
    @Test("Commands typed in a pane do not enter the developer's ~/.zsh_history", arguments: [false, true])
    func paneShellHistoryStaysOutOfDeveloperHistory(copiesEnvironment: Bool) async throws {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux = try TmuxDiscovery.find().path
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("imux-histprobe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer {
            for pid in TmuxSocketReaper.processes(onSocket: socket) { kill(pid, SIGKILL) }
            TmuxSocketReaper.removeSocketFile(socket)
            try? FileManager.default.removeItem(at: scratch)
        }
        try startServer(socket: socket, tmux: tmux, copiesEnvironment: copiesEnvironment)

        let marker = "IMUX_HISTORY_PROBE_\(UUID().uuidString.prefix(8))"
        let report = scratch.appendingPathComponent("histfile").path
        try TmuxSocketReaper.runTmux(
            ["send-keys", "-t", "probe",
             "print -r -- \"$HISTFILE\" > '\(report)'; : \(marker)", "Enter"],
            socket: socket, tmuxPath: tmux)

        // Must wait until the command has **really finished** before teardown: the shell writes only executed commands into history, and a zsh that reads the developer's
        // dotfiles takes 1.2–1.4 seconds to come up (measured); input that did not get to execute is only tty echo,
        // and teardown would write not a single line, so this test would stay green even when isolation is broken.
        let ran = await waitUntil(.seconds(20)) {
            FileManager.default.contents(atPath: report)?.last == UInt8(ascii: "\n")
        }
        try #require(ran, "the shell in the pane did not run the probe command within 20 seconds")
        let histfile = String(decoding: try Data(contentsOf: URL(fileURLWithPath: report)),
                              as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // The same teardown as the Harnesses: `kill-server` -> the shell in the pane receives SIGHUP -> writes history.
        let survivors = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux)
        #expect(survivors.isEmpty, "processes still left after teardown: \(survivors)")

        // Positive control: the marker really was written to the file the shell reported. Without this, the two absence
        // assertions below would also be green when "the shell wrote no history at all".
        let saved = await waitUntil(.seconds(20)) { file(histfile, contains: marker) }
        try #require(saved, "20 seconds after teardown \(histfile) still has no probe marker: the shell wrote no history, and this test loses its discriminating power")

        let developerHistory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".zsh_history").path
        #expect(histfile != developerHistory,
                "the HISTFILE of the shell in the pane is the developer's \(developerHistory): commands typed by the test would be appended to it at teardown")
        #expect(!file(developerHistory, contains: marker),
                "probe marker \(marker) was written into the developer's \(developerHistory)")
    }

    private func startServer(socket: String, tmux: String, copiesEnvironment: Bool) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["-L", socket, "new-session", "-d", "-s", "probe", "-x", "80", "-y", "24"]
        if copiesEnvironment { process.environment = ProcessInfo.processInfo.environment }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "tmux new-session exit code \(process.terminationStatus)")
    }

    /// Search by bytes: zsh's history file stores non-ASCII as metafied bytes, which are not valid UTF-8.
    private func file(_ path: String, contains marker: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: path) else { return false }
        return data.range(of: Data(marker.utf8)) != nil
    }

    /// Wait until the condition holds, at most `bound`; on timeout judge negative rather than hang.
    private func waitUntil(_ bound: Duration, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: bound)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}
