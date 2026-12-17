import Foundation
import Testing
import TmuxCore
import TmuxTestSupport
@testable import IMuxUI

@Suite("Per-session command history: file location, parsing, merging, search, rename")
struct SessionHistoryTests {
    private func date(_ epoch: TimeInterval) -> Date { Date(timeIntervalSince1970: epoch) }

    @Test("The test process's per-session history points to a temp directory: even when a test shell loads the real hook, it never writes to the developer's Application Support")
    func testProcessIsIsolated() {
        let root = SessionHistory.root().path
        #expect(root.hasSuffix("/imux-history"))
        #expect(!root.hasPrefix(NSHomeDirectory() + "/Library"))
    }

    @Test("Session name encoding matches the hook: % first, then /")
    func fileStem() {
        #expect(SessionHistory.fileStem("web") == "web")
        #expect(SessionHistory.fileStem("web%1/x") == "web%251%2Fx")
        let files = SessionHistory.files(root: URL(fileURLWithPath: "/h"), socket: "default", session: "a/b")
        #expect(files.map(\.path) == ["/h/default/a%2Fb.zsh_history", "/h/default/a%2Fb.bash_history"])
    }

    @Test("IMUX_HISTORY_DIR overrides the root directory; when unset it is History under Application Support")
    func root() {
        #expect(SessionHistory.root(environment: ["IMUX_HISTORY_DIR": "/tmp/x"], home: "/Users/u").path == "/tmp/x")
        #expect(SessionHistory.root(environment: [:], home: "/Users/u").path
                == "/Users/u/Library/Application Support/iMux/History")
    }

    @Test("zsh: extended format carries time; a trailing backslash continues the line into one entry; a line without prefix counts as one entry with no time")
    func parseZsh() {
        let text = ": 100:0;echo one\n: 101:0;echo \"a\\\nb\"\nhalf of a cut entry\n: 102:3;ls -la\n\n"
        #expect(SessionHistory.parseZsh(text) == [
            .init(command: "echo one", date: date(100)),
            .init(command: "echo \"a\nb\"", date: date(101)),
            .init(command: "half of a cut entry", date: nil),
            .init(command: "ls -la", date: date(102)),
        ])
    }

    @Test("bash: from a #epoch to the next timestamp is one entry; the old format before any timestamp is one entry per line")
    func parseBash() {
        let text = "old one\n#200\necho two\n#201\nfor i in 1 2\ndo echo $i; done\n"
        #expect(SessionHistory.parseBash(text) == [
            .init(command: "old one", date: nil),
            .init(command: "echo two", date: date(200)),
            .init(command: "for i in 1 2\ndo echo $i; done", date: date(201)),
        ])
    }

    @Test("Merge: sorted by time, newest first, only the latest occurrence of the same entry kept; entries without time inherit the previous entry's time")
    func merged() {
        let zsh: [SessionHistory.Entry] = [.init(command: "a", date: date(1)), .init(command: "b", date: date(5)),
                                           .init(command: "a", date: date(9))]
        let bash: [SessionHistory.Entry] = [.init(command: "c", date: date(3)), .init(command: "d", date: nil)]
        #expect(SessionHistory.merged([zsh, bash]).map(\.command) == ["a", "b", "d", "c"])
    }

    @Test("Search: case-insensitive, every word must appear; an empty query takes the latest 50")
    func search() {
        let entries = (0..<80).map { SessionHistory.Entry(command: "cmd \($0)", date: nil) }
            + [.init(command: "pnpm Dev --port 5173", date: nil), .init(command: "pnpm test", date: nil)]
        #expect(SessionHistory.search(entries, query: "").count == 50)
        #expect(SessionHistory.search(entries, query: "  dev PNPM ").map(\.command) == ["pnpm Dev --port 5173"])
        #expect(SessionHistory.search(entries, query: "cmd").count == 50)
        #expect(SessionHistory.search(entries, query: "nothing").isEmpty)
    }

    @Test("One-line display: newlines in a multi-line command are written as ↵")
    func singleLine() {
        #expect(SessionHistory.singleLine("a\nb") == "a ↵ b")
    }

    @Test("Rename: if the target is absent, rename; if the target exists, append to it and delete the source file; with no source file do nothing")
    func rename() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("imux-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("default")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(": 1:0;echo a\n".utf8).write(to: dir.appendingPathComponent("old.zsh_history"))
        SessionHistory.rename(root: root, socket: "default", from: "old", to: "new")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("old.zsh_history").path))
        #expect(try String(contentsOf: dir.appendingPathComponent("new.zsh_history"), encoding: .utf8) == ": 1:0;echo a\n")

        try Data(": 2:0;echo b\n".utf8).write(to: dir.appendingPathComponent("other.zsh_history"))
        SessionHistory.rename(root: root, socket: "default", from: "other", to: "new")
        #expect(try String(contentsOf: dir.appendingPathComponent("new.zsh_history"), encoding: .utf8)
                == ": 1:0;echo a\n: 2:0;echo b\n")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("other.zsh_history").path))

        SessionHistory.rename(root: root, socket: "default", from: "missing", to: "new")
        #expect(SessionHistory.load(root: root, socket: "default", session: "new").map(\.command) == ["echo b", "echo a"])
    }
}

/// Real tmux (isolated socket `imux-ui-*`) + real zsh / bash + the current hook revision: type commands -> kill the server -> a new shell in the same-named session,
/// the top of its history is the original commands; the order iMux reads is correct too. The shell uses its own ZDOTDIR / rc and history directory, never the developer's.
@Suite("Per-session command history: real tmux + shell", .serialized, .tmux(.shell))
struct SessionHistoryIntegrationTests {
    private struct Harness {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux: String
        let dir: URL
        var history: URL { dir.appendingPathComponent("history") }

        init() throws {
            tmux = try TmuxDiscovery.find().path
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("imux-hist-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        @discardableResult
        func cli(_ args: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmux)
            process.arguments = ["-L", socket, "-f", "/dev/null"] + args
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

        func hookRevision(_ target: String) -> Int? {
            (try? cli(["show", "-pv", "-t", target, "@imux_hook"]))
                .flatMap { PaneHookTag($0.trimmingCharacters(in: .whitespacesAndNewlines))?.revision }
        }

        func file(_ name: String) -> String {
            (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? ""
        }

        func kill() {
            _ = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux)
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func waitFor(_ bound: Duration = .seconds(8), _ condition: () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < bound {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return false
    }

    @Test("zsh: a command is recorded as soon as it runs; after a server restart, pressing Up in the same-named session first shows this session's commands (including multi-line ones)")
    func zshSurvivesServerRestart() async throws {
        let h = try Harness()
        defer { h.kill() }
        let hook = h.dir.appendingPathComponent("hook.zsh")
        try Data(ShellIntegrationShell.zsh.hookFileContents.utf8).write(to: hook)
        let zdotdir = h.dir.appendingPathComponent("zdot")
        try FileManager.default.createDirectory(at: zdotdir, withIntermediateDirectories: true)
        try Data("HISTFILE=\(h.dir.path)/global\nSAVEHIST=100\nHISTSIZE=100\nsource \(hook.path)\n".utf8)
            .write(to: zdotdir.appendingPathComponent(".zshrc"))
        try Data("echo global\n".utf8).write(to: h.dir.appendingPathComponent("global"))
        func start() async throws {
            try h.cli(["new-session", "-d", "-s", "web", "-x", "120", "-y", "20",
                       "-e", "ZDOTDIR=\(zdotdir.path)", "-e", "IMUX_HISTORY_DIR=\(h.history.path)", "zsh -i"])
            #expect(await waitFor { h.hookRevision("=web:") == ShellIntegrationShell.hookRevision })
            try await Task.sleep(for: .milliseconds(300))
        }
        try await start()
        try h.cli(["send-keys", "-t", "=web:", "echo one", "Enter"])
        try h.cli(["send-keys", "-t", "=web:", " echo secret", "Enter"])
        try h.cli(["send-keys", "-t", "=web:", "echo \"a", "Enter", "b\"", "Enter"])
        try h.cli(["send-keys", "-t", "=web:", "sleep 30", "Enter"])
        let file = SessionHistory.files(root: h.history, socket: h.socket, session: "web")[0]
        #expect(await waitFor { ((try? String(contentsOf: file, encoding: .utf8)) ?? "").contains("sleep 30") })
        // Kill the server while `sleep 30` is still running: zsh recorded it when the command started, without waiting for it to finish.
        try h.cli(["kill-server"])

        #expect(SessionHistory.load(root: h.history, socket: h.socket, session: "web").map(\.command)
                == ["sleep 30", "echo \"a\nb\"", "echo one"])

        try await start()
        try h.cli(["send-keys", "-t", "=web:", "fc -ln -3 > \(h.dir.path)/out", "Enter"])
        #expect(await waitFor { h.file("out").contains("sleep") })
        #expect(h.file("out").split(separator: "\n") == ["echo one", "echo \"a\\nb\"", "sleep 30"])
        // What the new shell reads in is the entries from the file; the backfill (fc -I) does not write them again.
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.components(separatedBy: ";echo one\n").count == 2)
    }

    @Test("zsh: when the hook is swapped into an already-open shell, commands typed before the swap are backfilled into the session history; reloading once more does not backfill again")
    func zshSeedsCommandsTypedBeforeTheHook() async throws {
        let h = try Harness()
        defer { h.kill() }
        let hook = h.dir.appendingPathComponent("hook.zsh")
        try Data(ShellIntegrationShell.zsh.hookFileContents.utf8).write(to: hook)
        let zdotdir = h.dir.appendingPathComponent("zdot")
        try FileManager.default.createDirectory(at: zdotdir, withIntermediateDirectories: true)
        // The rc does not load the hook: equivalent to this shell having been opened with an old hook (or none).
        try Data("HISTFILE=\(h.dir.path)/global\nSAVEHIST=100\nHISTSIZE=100\n".utf8)
            .write(to: zdotdir.appendingPathComponent(".zshrc"))
        try Data("echo global\n".utf8).write(to: h.dir.appendingPathComponent("global"))
        try h.cli(["new-session", "-d", "-s", "api", "-x", "120", "-y", "20",
                   "-e", "ZDOTDIR=\(zdotdir.path)", "-e", "IMUX_HISTORY_DIR=\(h.history.path)", "zsh -i"])
        try await Task.sleep(for: .milliseconds(800))
        for keys in ["echo before1", "echo before2", " echo spaced"] {
            try h.cli(["send-keys", "-t", "=api:", keys, "Enter"])
            try await Task.sleep(for: .milliseconds(150))
        }
        // The reload that iMux types on the user's behalf starts with a space and does not enter history.
        for _ in 0..<2 {
            try h.cli(["send-keys", "-t", "=api:", " source \(hook.path)", "Enter"])
            try await Task.sleep(for: .milliseconds(300))
        }
        #expect(await waitFor { h.hookRevision("=api:") == ShellIntegrationShell.hookRevision })
        try h.cli(["send-keys", "-t", "=api:", "echo after", "Enter"])
        let file = SessionHistory.files(root: h.history, socket: h.socket, session: "api")[0]
        #expect(await waitFor { ((try? String(contentsOf: file, encoding: .utf8)) ?? "").contains("echo after") })
        #expect(SessionHistory.load(root: h.history, socket: h.socket, session: "api").map(\.command)
                == ["echo after", "echo before2", "echo before1"])
    }

    @Test("Selecting an entry from the history dropdown: first clears the half-typed command on the command line, then replaces it with the selected one")
    @MainActor
    func insertReplacesTypedInput() async throws {
        let h = try Harness()
        defer { h.kill() }
        let hook = h.dir.appendingPathComponent("hook.zsh")
        try Data(ShellIntegrationShell.zsh.hookFileContents.utf8).write(to: hook)
        let zdotdir = h.dir.appendingPathComponent("zdot")
        try FileManager.default.createDirectory(at: zdotdir, withIntermediateDirectories: true)
        try Data("HISTFILE=\(h.dir.path)/global\nsource \(hook.path)\n".utf8)
            .write(to: zdotdir.appendingPathComponent(".zshrc"))
        try h.cli(["new-session", "-d", "-s", "web", "-x", "120", "-y", "20",
                   "-e", "ZDOTDIR=\(zdotdir.path)", "-e", "IMUX_HISTORY_DIR=\(h.history.path)", "zsh -i"])
        #expect(await poll { h.hookRevision("=web:") == ShellIntegrationShell.hookRevision })
        try await Task.sleep(for: .milliseconds(300))
        // The cursor sits in the middle of the half-typed command: the replacement must clear the whole line, not only the part before the cursor.
        try h.cli(["send-keys", "-t", "=web:", "-l", "echo half-typed"])
        try h.cli(["send-keys", "-t", "=web:", "Left", "Left", "Left"])
        let pane = try h.cli(["list-panes", "-t", "=web:", "-F", "#{pane_id}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Poll on the main thread: `waitFor` is non-isolated and cannot take a closure from @MainActor.
        func poll(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<270 where !condition() { try? await Task.sleep(for: .milliseconds(30)) }
            return condition()
        }
        let session = IMuxSession(socketName: h.socket, tmuxPath: h.tmux)
        try await session.start()
        session.insertCommand("echo replaced", pane: pane, run: true)
        let file = SessionHistory.files(root: h.history, socket: h.socket, session: "web")[0]
        #expect(await poll { ((try? String(contentsOf: file, encoding: .utf8)) ?? "").contains("replaced") })
        #expect(SessionHistory.load(root: h.history, socket: h.socket, session: "web").map(\.command) == ["echo replaced"])
        session.invalidate()
        await session.shutdown()
    }

    @Test("bash 3.2: the previous command is recorded when returning to the prompt; empty Enter and space-prefixed ones are not recorded; the new shell reads them back, ranked above the global history")
    func bashSurvivesServerRestart() async throws {
        let h = try Harness()
        defer { h.kill() }
        let hook = h.dir.appendingPathComponent("hook.bash")
        try Data(ShellIntegrationShell.bash.hookFileContents.utf8).write(to: hook)
        let rc = h.dir.appendingPathComponent("bashrc")
        try Data("HISTFILE=\(h.dir.path)/bglobal\n. \(hook.path)\n".utf8).write(to: rc)
        try Data("echo global\n".utf8).write(to: h.dir.appendingPathComponent("bglobal"))
        func start() async throws {
            try h.cli(["new-session", "-d", "-s", "api", "-x", "120", "-y", "20",
                       "-e", "IMUX_HISTORY_DIR=\(h.history.path)", "/bin/bash --rcfile \(rc.path) -i"])
            #expect(await waitFor { h.hookRevision("=api:") == ShellIntegrationShell.hookRevision })
            try await Task.sleep(for: .milliseconds(300))
        }
        try await start()
        for keys in ["echo one", "", " echo secret", "echo two"] {
            try h.cli(["send-keys", "-t", "=api:", keys, "Enter"])
            try await Task.sleep(for: .milliseconds(150))
        }
        let file = SessionHistory.files(root: h.history, socket: h.socket, session: "api")[1]
        #expect(await waitFor { ((try? String(contentsOf: file, encoding: .utf8)) ?? "").contains("echo two") })
        try h.cli(["kill-server"])

        #expect(SessionHistory.load(root: h.history, socket: h.socket, session: "api").map(\.command)
                == ["echo two", "echo one"])

        try await start()
        try h.cli(["send-keys", "-t", "=api:", "fc -ln -2 > \(h.dir.path)/bout", "Enter"])
        #expect(await waitFor { h.file("bout").contains("two") })
        #expect(h.file("bout").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                == ["echo one", "echo two"])
    }
}
