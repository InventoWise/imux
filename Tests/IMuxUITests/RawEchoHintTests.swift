import CommandBook
import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

@Suite("\"Arrow keys become ^[[A\" hint: criteria and wording")
struct RawEchoDetectorTests {
    private let up: [UInt8] = [0x1B, 0x5B, 0x41]
    private let t0 = Date(timeIntervalSince1970: 1_000)

    /// The first group is CSI (ESC [ A), the second is SS3 in application cursor mode (ESC O A); echoed as ^[OA also counts.
    @Test("Arrow key sent, literal echo in output within 1.5 s -> report once; another chunk does not report again",
          arguments: [([UInt8]([0x1B, 0x5B, 0x41]), "^[[A"), ([UInt8]([0x1B, 0x4F, 0x41]), "^[OA")])
    func detects(key: [UInt8], echo: String) {
        var detector = RawEchoDetector()
        detector.noteInput(key, now: t0)
        let fired1 = detector.noteOutput(Array(echo.utf8), now: t0.addingTimeInterval(0.05))
        #expect(fired1)
        let fired2 = detector.noteOutput(Array(echo.utf8), now: t0.addingTimeInterval(0.1))
        #expect(!fired2)
    }

    @Test("No report: no escape key pressed, outside the time window, no ^[[ in output, plain letter keys")
    func ignores() {
        var noKey = RawEchoDetector()
        let fired4 = noKey.noteOutput(Array("^[[A".utf8), now: t0)
        #expect(!fired4)

        var late = RawEchoDetector()
        late.noteInput(up, now: t0)
        let fired5 = late.noteOutput(Array("^[[A".utf8), now: t0.addingTimeInterval(2))
        #expect(!fired5)

        var shell = RawEchoDetector()
        shell.noteInput(up, now: t0)
        // Interactive zsh's response to arrow keys (verified on tmux 3.6a): bell plus redraw, no ^[
        let fired6 = shell.noteOutput([0x07, 0x7E], now: t0)
        #expect(!fired6)

        var letter = RawEchoDetector()
        letter.noteInput(Array("a".utf8), now: t0)
        let fired7 = letter.noteOutput(Array("^[[A".utf8), now: t0)
        #expect(!fired7)
    }

    @Test("ssh -N detection: -N, -fN, combined -NL all count; -o values and forwarding specs don't")
    func tunnelSSH() {
        func hint(_ argv: [String]?) -> RawEchoHint { RawEchoHint(paneID: "%1", command: "ssh", argv: argv) }
        #expect(hint(["ssh", "-N", "-L", "37019:172.19.0.2:27017", "ec2-user@h"]).isTunnelSSH)
        #expect(hint(["ssh", "-fN", "-L", "1:2:3", "h"]).isTunnelSSH)
        #expect(hint(["ssh", "-NL", "1:h:2", "h"]).isTunnelSSH)
        #expect(!hint(["ssh", "ec2-user@h"]).isTunnelSSH)
        #expect(!hint(["ssh", "-o", "ServerAliveInterval=30", "h"]).isTunnelSSH)
        #expect(!hint(nil).isTunnelSSH)
        #expect(!RawEchoHint(paneID: "%1", command: "sleep", argv: ["sleep", "-N"]).isTunnelSSH)
    }

    @Test("Wording: ssh -N says the tunnel is working and suggests -fN; ssh says it may be stuck; others say Ctrl-C or open a new pane")
    func advice() {
        let tunnel = RawEchoHint(paneID: "%1", command: "ssh", argv: ["ssh", "-N", "-L", "1:h:2", "h"])
        #expect(tunnel.advice.contains("tunnel is working") && tunnel.advice.contains("-fN"))
        #expect(tunnel.interruptTitle == "Close Tunnel (Ctrl-C)")
        let ssh = RawEchoHint(paneID: "%1", command: "ssh", argv: ["ssh", "h"])
        #expect(ssh.advice.contains("stuck"))
        let sleep = RawEchoHint(paneID: "%1", command: "sleep", argv: nil)
        #expect(sleep.title.contains("“sleep”") && sleep.advice.contains("open a new pane"))
        #expect(sleep.interruptTitle == "End It (Ctrl-C)")
    }

    @Test("Foreground process: the shallowest descendant under the shell whose name matches")
    func foregroundPID() {
        func proc(_ pid: Int32, _ ppid: Int32, _ name: String) -> ProcessSummary {
            ProcessSummary(pid: pid, ppid: ppid, pgid: pid, uid: 501, startedAt: 0, hasTTY: true, name: name)
        }
        let table = [proc(100, 1, "zsh"), proc(200, 100, "bash"), proc(300, 200, "ssh"), proc(400, 300, "ssh"),
                     proc(500, 1, "ssh")]
        #expect(RawEchoHints.foregroundPID(command: "ssh", shellPID: 100, in: table) == 300)
        #expect(RawEchoHints.foregroundPID(command: "vim", shellPID: 100, in: table) == nil)
    }

    @Test("After dismissal the same program in the same pane is not hinted again; a different program is")
    @MainActor
    func dismissal() {
        let hints = RawEchoHints()
        let sleep = RawEchoHint(paneID: "%1", command: "sleep", argv: nil)
        hints.show(sleep)
        #expect(hints.current == sleep)
        hints.dismiss()
        hints.show(sleep)
        #expect(hints.current == nil)
        let tail = RawEchoHint(paneID: "%1", command: "tail", argv: nil)
        hints.show(tail)
        #expect(hints.current == tail)
    }
}

/// Real tmux (isolated socket `imux-ui-*`): the hint appears on an arrow key while sleep is in the foreground, not at the shell prompt.
@Suite("\"Arrow keys become ^[[A\" hint: end to end", .serialized, .tmux(.shell))
@MainActor
struct RawEchoFlowTests {
    final class NullSink: TerminalSink {
        func feed(_ bytes: [UInt8]) {}
        func resize(cols: Int, rows: Int) {}
    }

    private func cli(_ tmux: String, _ socket: String, _ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["-L", socket] + args
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func waitUntil(_ bound: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: bound)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test("Up arrow at the shell prompt gives no hint; with sleep in the foreground it does, and the program exits after clicking \"Kill it\"")
    func endToEnd() async throws {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux = try TmuxDiscovery.find().path
        // This pane's zsh uses its own empty ZDOTDIR, i.e. empty history: below we press Up at the prompt,
        // and anything in history would be recalled onto the command line, so the `sleep 60` typed afterwards would be appended to it and the foreground would never see sleep.
        // `TestShellIsolation`'s ZDOTDIR is shared by the whole test process; shells of tests that ran earlier write
        // their history into it on exit (measured in a full serial run: the screen showed `sleep 30sleep 60`, with `sleep 30` coming from
        // PaneProcessWatcherTests / PaneStatusSubscriptionTests); running alone the history is empty, so it doesn't show.
        let zdotdir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("imux-rawecho-zdotdir-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: zdotdir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: zdotdir) }   // the shell writes history only after teardown, so this goes after reap
        defer { _ = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux) }
        _ = try cli(tmux, socket, ["new-session", "-d", "-s", "a", "-x", "100", "-y", "30",
                                   "-e", "ZDOTDIR=\(zdotdir.path)"])
        let session = IMuxSession(socketName: socket, tmuxPath: tmux)
        defer { session.invalidate() }
        session.bind(sink: NullSink())
        try await session.start()
        let a = try #require(session.model.sessions.first { $0.name == "a" }?.sessionID)
        session.reveal(sessionID: a)
        try await session.select(sessionID: a)
        let paneID = try cli(tmux, socket, ["list-panes", "-t", "a", "-F", "#{pane_id}"])
        let controller = try #require(session.paneGroup.controller(for: paneID))
        // Wait for the shell to start and the prompt to finish drawing (foreground in the snapshot is the shell).
        #expect(await waitUntil { ["zsh", "bash"].contains(session.model.snapshot?.pane(paneID)?.currentCommand ?? "") })
        try await Task.sleep(for: .milliseconds(500))

        // Absence uses a fixed window: the shell handles arrow keys itself and does not echo ^[
        controller.handleInput([0x1B, 0x5B, 0x41])
        try await Task.sleep(for: .seconds(1))
        #expect(session.rawEcho.current == nil, "no hint expected at the shell prompt")

        _ = try cli(tmux, socket, ["send-keys", "-t", paneID, "sleep 60", "Enter"])
        #expect(await waitUntil { session.model.snapshot?.pane(paneID)?.currentCommand == "sleep" })
        controller.handleInput([0x1B, 0x5B, 0x41])
        #expect(await waitUntil { session.rawEcho.current?.command == "sleep" }, "hint expected while sleep is in the foreground")
        #expect(session.rawEcho.current?.argv?.first?.hasSuffix("sleep") == true, "argv comes from libproc")

        let hint = try #require(session.rawEcho.current)
        session.interruptForeground(hint)
        #expect(session.rawEcho.current == nil)
        #expect(await waitUntil { session.model.snapshot?.pane(paneID)?.currentCommand != "sleep" },
                "foreground returns to the shell after Ctrl-C")
        await session.shutdown()
    }
}
