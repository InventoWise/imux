import Foundation
import SwiftTerm
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

final class Recorder { var bytes: [UInt8] = [] }

final class NoopDelegate: TerminalDelegate {
    var recorder: Recorder?
    func send(source: Terminal, data: ArraySlice<UInt8>) { recorder?.bytes += data }
}

@Suite("Reloading the hook in already-open shells: decisions")
struct ShellHookReloaderPlanTests {
    private func action(_ tag: PaneHookTag?, _ foreground: String?, revision: Int = 2,
                        name: String? = "zsh") -> ShellHookReloader.Action {
        ShellHookReloader.action(tag: tag, foreground: foreground, shell: .zsh, revision: revision,
                                 processName: { _ in name })
    }

    @Test("@imux_hook parsing: version:pid; invalid = nil")
    func parseTag() {
        #expect(PaneHookTag("2:123") == PaneHookTag(revision: 2, reloadPID: 123))
        #expect(PaneHookTag("2:0") == PaneHookTag(revision: 2, reloadPID: 0))
        #expect(PaneHookTag("") == nil)
        #expect(PaneHookTag("x:1") == nil)
        #expect(PaneHookTag("2") == nil)
        #expect(PaneHookTag("2:-1") == nil)
    }

    @Test("Already current: leave alone; an older revision with a reload signal gets a signal; an earlier hook gets typed input when idle and waits when busy")
    func actions() {
        #expect(action(PaneHookTag(revision: 2, reloadPID: 9), "vim") == .current)
        // After revision 3 ships, a revision-2 shell reloads on signal: sent even when busy, the shell itself waits for the command to finish
        #expect(action(PaneHookTag(revision: 2, reloadPID: 9), "vim", revision: 3) == .signal(pid: 9))
        // pid 0 = the user handles USR1 themselves; the pid now belongs to someone else (not zsh): no signal in either case
        #expect(action(PaneHookTag(revision: 2, reloadPID: 0), "zsh", revision: 3) == .keys)
        #expect(action(PaneHookTag(revision: 2, reloadPID: 9), "zsh", revision: 3, name: "node") == .keys)
        #expect(action(nil, "zsh") == .keys)
        #expect(action(nil, "-zsh") == .keys)
        #expect(action(nil, "vim") == .waitIdle)
        #expect(action(nil, nil) == .waitIdle)
        #expect(action(nil, "bash") == .skipOtherShell)
    }

    @Test("Foreground zsh running a script / command string: wait for it to finish, no Ctrl-C; an interactive zsh gets typed input as usual")
    func scriptShellWaits() {
        func act(_ argv: [String]?) -> ShellHookReloader.Action {
            ShellHookReloader.action(tag: nil, foreground: "zsh", shell: .zsh, foregroundArgv: argv,
                                     processName: { _ in "zsh" })
        }
        // Two shapes measured with `ps -o args` on 2026-12-13
        #expect(act(["/bin/zsh", "-f", "/tmp/run.zsh"]) == .waitIdle)
        #expect(act(["-zsh"]) == .keys)
        #expect(act(nil) == .keys, "when argv cannot be read, decide by name")
    }

    @Test("argv decision: options only = interactive; with operands, -c, or anything after -- = running")
    func runsScript() {
        for argv in [["-zsh"], ["zsh"], ["zsh", "-l"], ["/bin/zsh", "-il"], ["bash", "--login"],
                     ["zsh", "-o", "vi"], ["zsh", "+o", "nomatch"], ["zsh", "-f", "-i"], ["zsh", "--"]] {
            #expect(!ShellHookReloader.runsScript(argv), "\(argv)")
        }
        for argv in [["/bin/zsh", "-f", "/tmp/run.zsh"], ["zsh", "run.zsh"], ["zsh", "-c", "sleep 1"],
                     ["bash", "-lc", "make"], ["zsh", "-o", "vi", "run.zsh"], ["zsh", "--", "run.zsh"],
                     ["sh", "-", "x"]] {
            #expect(ShellHookReloader.runsScript(argv), "\(argv)")
        }
    }

    @Test("Typed input: Ctrl-C clears the line (independent of keybindings), a source with a leading space, Enter")
    func keys() {
        let commands = ShellHookReloader.keyCommands(pane: "%3", hookFile: "~/.config/imux/shell-integration.zsh")
        #expect(commands.first == "send-keys -t %3 C-c")
        #expect(commands.last == "send-keys -t %3 Enter")
        let hex = commands[1].split(separator: " ").dropFirst(4).compactMap { UInt8($0, radix: 16) }
        #expect(String(decoding: hex, as: UTF8.self) == " source ~/.config/imux/shell-integration.zsh")
    }

    @Test("The pending count excludes shells already current and other shells")
    func pending() {
        let plan: [String: ShellHookReloader.Action] = ["%1": .current, "%2": .keys, "%3": .waitIdle,
                                                        "%4": .skipOtherShell, "%5": .signal(pid: 1)]
        #expect(ShellHookReloadSummary.pending(plan) == 3)
    }
}

/// Real tmux, isolated socket `imux-ui-*`, real zsh (`ZDOTDIR` already pointed at an empty directory by `TestShellIsolation`).
@Suite("Reloading the hook in already-open shells: real tmux", .serialized, .tmux(.shell))
@MainActor
struct ShellHookReloaderIntegrationTests {
    final class RecordingSink: TerminalSink {
        func feed(_ bytes: [UInt8]) {}
        func resize(cols: Int, rows: Int) {}
    }

    private struct Harness {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux: String
        let dir: URL

        init() throws {
            tmux = try TmuxDiscovery.find().path
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("imux-reload-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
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
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }

        func tag(_ pane: String) -> PaneHookTag? {
            (try? cli(["show", "-pv", "-t", pane, "@imux_hook"]))
                .flatMap { PaneHookTag($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }

        func pane(_ target: String) throws -> String {
            try cli(["list-panes", "-t", target, "-F", "#{pane_id}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func kill() {
            _ = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux)
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func waitFor(_ bound: Duration = .seconds(6), _ condition: () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < bound {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    final class BytesSink: TerminalSink {
        var bytes: [UInt8] = []
        func feed(_ bytes: [UInt8]) { self.bytes += bytes }
        func resize(cols: Int, rows: Int) {}
    }

    /// End to end: the restored screen has no marks -> `onPaneRestored` -> USR1 -> zsh redraws the prompt with A / B ->
    /// feed all the bytes the sink received (restore + redraw) to SwiftTerm, click in the input, and the correct number of left-arrow keys is sent.
    @Test("After switching to a pane: the restored screen gets its marks back through a zsh redraw, and click-to-position works immediately")
    func redrawAfterRestore() async throws {
        let h = try Harness()
        defer { h.kill() }
        let hook = h.dir.appendingPathComponent("hook.zsh")
        try Data(ShellIntegrationShell.zsh.hookFileContents.utf8).write(to: hook)
        try h.cli(["new-session", "-d", "-s", "a", "-x", "80", "-y", "12", "zsh -i"])
        let pane = try h.pane("a:")
        try await Task.sleep(for: .milliseconds(800))
        try h.cli(["send-keys", "-t", pane, "source \(hook.path)", "Enter"])
        #expect(await waitFor { h.tag(pane)?.revision == ShellIntegrationShell.hookRevision })
        try h.cli(["send-keys", "-t", pane, "-l", "echo hello world"])
        try await Task.sleep(for: .milliseconds(300))

        let session = IMuxSession(socketName: h.socket, tmuxPath: h.tmux)
        let sink = BytesSink()
        session.bind(sink: sink)
        var restored: [String] = []
        let reloader = ShellHookReloader(session: session, processes: nil)
        session.onPaneRestored = { pane in
            restored.append(pane)
            Task { @MainActor in await reloader.redrawPrompt(pane: pane) }
        }
        try await session.start()
        let a = try #require(session.model.sessions.first { $0.name == "a" }?.sessionID)
        session.reveal(sessionID: a)
        try await session.select(sessionID: a)
        #expect(await waitFor { restored.contains(pane) })
        let marker = Array("\u{1B}]133;B".utf8)
        #expect(await waitFor { sink.bytes.firstRange(of: marker) != nil }, "zsh did not redraw the prompt")

        let delegate = NoopDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 12))
        let output = Recorder()
        terminal.feed(byteArray: sink.bytes)
        let row = try #require((0..<12).first {
            terminal.getLine(row: $0)?.translateToString(trimRight: true).hasSuffix("echo hello world") == true })
        let text = try #require(terminal.getLine(row: row)?.translateToString(trimRight: true))
        let col = text.count - "world".count
        delegate.recorder = output   // query replies during feeding do not count
        // Click coordinates are absolute buffer rows: the trailing newline at restore scrolled the screen by one row (`calculateMouseHit` in the view also uses absolute rows).
        #expect(terminal.handleSemanticPromptClick(at: Position(col: col, row: row + terminal.getTopVisibleRow())))
        #expect(output.bytes == Array(repeating: Array("\u{1B}[D".utf8), count: 5).flatMap { $0 })
        session.invalidate()
        await session.shutdown()
    }

    @Test("An idle pane gets typed input, a busy pane is caught up after returning to the prompt, a hook with a signal reloads on USR1; an unfinished draft without Enter is not executed")
    func reloadsOpenShells() async throws {
        let h = try Harness()
        defer { h.kill() }
        // Old hook: emits only A and does not write @imux_hook (the revision-1 shape). New hook: the current revision's body.
        let oldHook = h.dir.appendingPathComponent("old.zsh")
        try Data("_imux_precmd() { printf '\\e]133;A\\a'; }\nprecmd_functions+=(_imux_precmd)\n".utf8).write(to: oldHook)
        let newHook = h.dir.appendingPathComponent("new.zsh")
        try Data(ShellIntegrationShell.zsh.hookFileContents.utf8).write(to: newHook)

        // An interactive zsh is running a zsh script: the foreground name is also zsh, and it must not be treated as idle.
        let script = h.dir.appendingPathComponent("run.zsh")
        try Data("#!/bin/zsh -f\nsleep 3\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        for name in ["idle", "busy", "sig", "script"] {
            try h.cli(["new-session", "-d", "-s", name, "-x", "120", "-y", "20", "zsh -i"])
        }
        let idle = try h.pane("idle:"), busy = try h.pane("busy:"), sig = try h.pane("sig:")
        let scripted = try h.pane("script:")
        try await Task.sleep(for: .milliseconds(800))
        for pane in [idle, busy, scripted] { try h.cli(["send-keys", "-t", pane, "source \(oldHook.path)", "Enter"]) }
        try h.cli(["send-keys", "-t", sig, "source \(newHook.path)", "Enter"])
        #expect(await waitFor { h.tag(sig)?.revision == ShellIntegrationShell.hookRevision })
        try h.cli(["send-keys", "-t", busy, "sleep 2", "Enter"])
        try h.cli(["send-keys", "-t", scripted, "\(script.path); echo SCRIPT-DONE-$?", "Enter"])
        try h.cli(["send-keys", "-t", idle, "-l", "echo 不该执行的草稿"])

        let session = IMuxSession(socketName: h.socket, tmuxPath: h.tmux)
        session.bind(sink: RecordingSink())
        try await session.start()
        let observer = CommandObserver(store: CommandBookStore(), model: session.model, bootTime: { nil })
        observer.startWatcher()
        defer { observer.stop() }
        #expect(await waitFor { observer.paneProcesses.foregroundByPane[busy] == "sleep" })
        #expect(await waitFor { observer.paneProcesses.namesByPane[scripted]?.contains("sleep") == true })

        let reloader = ShellHookReloader(session: session, processes: observer.paneProcesses)
        let plan = try #require(await reloader.plan(shell: .zsh))
        #expect(plan[idle] == .keys)
        #expect(plan[busy] == .waitIdle)
        #expect(plan[scripted] == .waitIdle, "a zsh running a script was treated as idle")
        #expect(plan[sig] == .current)

        // Signal path: clear the tag and send USR1; the hook's reload will write it back.
        try h.cli(["set", "-pu", "-t", sig, "@imux_hook"])
        let pid = try #require(h.tag(sig) == nil ? Int32(try h.cli(["display", "-p", "-t", sig, "#{pane_pid}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)) : nil)
        var full = plan
        full[sig] = .signal(pid: pid)
        let summary = reloader.apply(full, shell: .zsh, hookFile: newHook.path)
        #expect(summary == ShellHookReloadSummary(applied: 2, waiting: 2))

        #expect(await waitFor { h.tag(idle)?.revision == ShellIntegrationShell.hookRevision }, "the idle pane did not load the new hook")
        #expect(await waitFor { h.tag(sig)?.revision == ShellIntegrationShell.hookRevision }, "USR1 did not make the hook with a signal reload")
        #expect(h.tag(busy) == nil, "the busy pane must not be disturbed")
        #expect(await waitFor(.seconds(8)) { h.tag(busy)?.revision == ShellIntegrationShell.hookRevision }, "the busy pane was not caught up after returning to the prompt")
        #expect(await waitFor(.seconds(8)) { h.tag(scripted)?.revision == ShellIntegrationShell.hookRevision },
                "not caught up after the script finished and returned to the prompt")
        #expect(try h.cli(["capture-pane", "-p", "-t", scripted]).contains("SCRIPT-DONE-0"), "the script was interrupted")
        #expect(reloader.waiting.isEmpty)
        let screen = try h.cli(["capture-pane", "-p", "-t", idle])
        #expect(!screen.contains("\n不该执行的草稿"), "the draft was executed: \(screen)")
        session.invalidate()
        await session.shutdown()
    }
}

@Suite("Asking zsh to redraw the prompt after switching windows: decisions")
struct ShellHookRedrawPlanTests {
    @Test("Send the signal only to an idle zsh, hook revision 3 or later, whose pid is still zsh")
    func redraw() {
        let zsh: (Int32) -> String? = { _ in "zsh" }
        #expect(ShellHookReloader.redrawPID(tag: PaneHookTag(revision: 3, reloadPID: 7), foreground: "-zsh",
                                            processName: zsh) == 7)
        #expect(ShellHookReloader.redrawPID(tag: PaneHookTag(revision: 2, reloadPID: 7), foreground: "zsh",
                                            processName: zsh) == nil)
        #expect(ShellHookReloader.redrawPID(tag: PaneHookTag(revision: 3, reloadPID: 0), foreground: "zsh",
                                            processName: zsh) == nil)
        #expect(ShellHookReloader.redrawPID(tag: PaneHookTag(revision: 3, reloadPID: 7), foreground: "vim",
                                            processName: zsh) == nil)
        #expect(ShellHookReloader.redrawPID(tag: PaneHookTag(revision: 3, reloadPID: 7), foreground: "zsh",
                                            processName: { _ in "node" }) == nil)
        #expect(ShellHookReloader.redrawPID(tag: nil, foreground: "zsh", processName: zsh) == nil)
    }
}
