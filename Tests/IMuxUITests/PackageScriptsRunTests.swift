import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// After clicking the "package.json" submenu it really lands in the right pane and the right directory: one case for each of the three entry points, plus two cases where the pane is busy.
/// The menu item goes through the same `OverlayCoordinator.packageScriptsItem` as `ContentView`, then calls the submenu item's action to see what happens in real tmux.
/// Busy detection and stop use the foreground command tmux reports (`environment`), without starting the command notebook.
@Suite("package.json scripts land in tmux", .serialized, .tmux(.commandBook))
@MainActor
struct PackageScriptsRunTests {
    private struct Harness {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux: String
        /// Project directory holding package.json; the base session starts in its parent directory, different from the project directory.
        /// tmux reports `/private/var/…` while here it is `/var/…`: directories are always compared with `IMuxSession.samePath`.
        let project: String
        let outside: String

        init() throws {
            tmux = try TmuxDiscovery.find().path
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("imux-pkg-run-\(UUID().uuidString.prefix(6))")
            outside = root.path
            project = root.appendingPathComponent("my app").path
            try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
            // The body writes a marker file: when npm can be found in the test environment, this also proves the script really ran.
            try #"{"scripts":{"where":"pwd > ran.txt"}}"#.write(toFile: project + "/package.json",
                                                                atomically: true, encoding: .utf8)
        }

        @discardableResult
        func cli(_ args: [String]) throws -> String {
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

        func kill() { _ = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux) }

        var npmAvailable: Bool {
            (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").contains {
                FileManager.default.isExecutableFile(atPath: "\($0)/npm")
            }
        }
    }

    private func connect(_ h: Harness, cwd: String) async throws -> (IMuxSession, pane: String) {
        try h.cli(["new-session", "-d", "-s", "base", "-c", cwd, "-x", "100", "-y", "30"])
        let session = IMuxSession(socketName: h.socket, tmuxPath: h.tmux)
        try await session.start()
        return (session, try h.cli(["list-panes", "-t", "=base:", "-F", "#{pane_id}"]))
    }

    /// The foreground is classified by the command tmux reports (`category` can be overridden to simulate editors and the like); stop = wait to return to the shell after Ctrl-C.
    private func environment(_ session: IMuxSession,
                             category: @escaping (String) -> ProcessCategory = { ProcessCategory.classify(command: $0) })
        -> ScriptRunEnvironment {
        ScriptRunEnvironment(
            foreground: { pane in (pane.currentCommand, category(pane.currentCommand)) },
            stop: { paneID in
                session.enqueue("send-keys -t \(paneID) C-c")
                for _ in 0..<100 {
                    await session.refreshSnapshot()
                    if let pane = session.model.snapshot?.pane(paneID),
                       ProcessCategory.classify(command: pane.currentCommand) == .idleShell { return true }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                return false
            })
    }

    private func pane(_ session: IMuxSession, _ id: String) async throws -> TmuxPaneInfo {
        await session.refreshSnapshot()
        return try #require(session.model.snapshot?.pane(id))
    }

    /// Make the pane run `sleep` in the foreground and wait for the snapshot to recognize it.
    private func occupy(_ h: Harness, _ session: IMuxSession, pane id: String) async throws {
        try h.cli(["send-keys", "-t", id, "sleep 600", "Enter"])
        #expect(await poll {
            try h.cli(["display", "-p", "-t", id, "#{pane_current_command}"]) == "sleep"
        })
        await session.refreshSnapshot()
    }

    private func poll(_ condition: () throws -> Bool) async -> Bool {
        for _ in 0..<150 where (try? condition()) != true { try? await Task.sleep(for: .milliseconds(40)) }
        return (try? condition()) == true
    }

    /// The command was really typed into this pane; when npm is on PATH additionally require the script to leave the marker file.
    private func expectRan(_ h: Harness, pane: String, command: String) async {
        #expect(await poll { try h.cli(["capture-pane", "-p", "-t", pane]).contains(command) },
                "\(command) should appear in pane \(pane)")
        if h.npmAvailable {
            #expect(await poll { FileManager.default.fileExists(atPath: h.project + "/ran.txt") }, "the script should really have run")
        }
    }

    private func currentPath(_ h: Harness, _ pane: String) throws -> String {
        try h.cli(["display", "-p", "-t", pane, "#{pane_current_path}"])
    }

    @Test("terminal area: run npm run where directly in the pane's current directory")
    func terminalArea() async throws {
        let h = try Harness()
        defer { h.kill() }
        let (session, id) = try await connect(h, cwd: h.project)
        let overlays = OverlayCoordinator()
        let info = try await pane(session, id)
        let item = try #require(overlays.packageScriptsItem(directory: info.currentPath, pane: info, session: session,
                                                            environment: environment(session)))
        item.submenu?.first?.action?()

        await expectRan(h, pane: id, command: "npm run where")
        session.invalidate()
        await session.shutdown()
    }

    @Test("file browser: when the focused pane is in another directory, cd to the directory of package.json first and then run")
    func fileBrowser() async throws {
        let h = try Harness()
        defer { h.kill() }
        let (session, id) = try await connect(h, cwd: h.outside)
        let overlays = OverlayCoordinator()
        let item = try #require(overlays.packageScriptsItem(directory: h.project, pane: try await pane(session, id),
                                                            session: session, environment: environment(session)))
        item.submenu?.first?.action?()

        #expect(await poll { IMuxSession.samePath(try currentPath(h, id), h.project) }, "the pane should cd to the project directory")
        await expectRan(h, pane: id, command: "cd 'my app' && npm run where")
        session.invalidate()
        await session.shutdown()
    }

    @Test("left sidebar session row: runs in that session's active pane (does not open a new session), and switches to it")
    func sidebarSessionRow() async throws {
        let h = try Harness()
        defer { h.kill() }
        let (session, _) = try await connect(h, cwd: h.outside)
        try h.cli(["new-session", "-d", "-s", "web", "-c", h.project])
        await session.refreshSnapshot()
        let web = try #require(session.model.sessions.first { $0.name == "web" })
        let webPane = try h.cli(["list-panes", "-t", "=web:", "-F", "#{pane_id}"])
        let overlays = OverlayCoordinator()
        let actions = overlays.sessionMenuActions(session, scripts: environment(session))
        let item = try #require(actions.packageScripts(h.project, web.sessionID))
        item.submenu?.first?.action?()

        await expectRan(h, pane: webPane, command: "npm run where")
        #expect(try h.cli(["list-sessions", "-F", "#{session_name}"]).split(separator: "\n").sorted() == ["base", "web"],
                "should not open a new session")
        #expect(await poll { session.model.selectedSessionID == web.sessionID }, "should switch to web")
        session.invalidate()
        await session.shutdown()
    }

    @Test("pane running sleep (other category): ask first on click, after confirming Ctrl-C, return to the prompt and then run")
    func busyStopsThenRuns() async throws {
        let h = try Harness()
        defer { h.kill() }
        let (session, id) = try await connect(h, cwd: h.project)
        try await occupy(h, session, pane: id)
        let overlays = OverlayCoordinator()
        let item = try #require(overlays.packageScriptsItem(directory: h.project, pane: try await pane(session, id),
                                                            session: session, environment: environment(session)))
        let submenu = try #require(item.submenu)
        #expect(submenu.first?.title == "sleep is running here and will be stopped first")
        submenu.first { $0.title.hasPrefix("where") }?.action?()

        #expect(overlays.scriptStop?.running == "sleep", "should ask for confirmation first, not type directly")
        #expect(try h.cli(["display", "-p", "-t", id, "#{pane_current_command}"]) == "sleep")
        // Following the order of the confirm dialog: the button action runs first, then closing the dialog sets `isPresented` to false, and only then does the Task start.
        let task = overlays.stopAndRun(session: session)
        overlays.scriptStopBinding.wrappedValue = false
        await task?.value

        #expect(overlays.scriptStopFailure == nil)
        await expectRan(h, pane: id, command: "npm run where")
        session.invalidate()
        await session.shutdown()
    }

    @Test("\"Stop sleep (Ctrl-C)\" is in the parent menu: given even without package.json, only stops, runs nothing else")
    func stopItemOnlyStops() async throws {
        let h = try Harness()
        defer { h.kill() }
        let (session, id) = try await connect(h, cwd: h.outside)   // outside has no package.json
        try await occupy(h, session, pane: id)
        let overlays = OverlayCoordinator()
        let info = try await pane(session, id)
        #expect(overlays.packageScriptsItem(directory: info.currentPath, pane: info, session: session,
                                            environment: environment(session)) == nil)
        let stop = try #require(overlays.stopItem(pane: info, session: session, environment: environment(session)))
        #expect(stop.title == "Stop sleep (Ctrl-C)")
        stop.action?()

        #expect(await poll {
            ProcessCategory.classify(command: try h.cli(["display", "-p", "-t", id, "#{pane_current_command}"])) == .idleShell
        }, "sleep should be stopped")
        #expect(overlays.stopItem(pane: try await pane(session, id), session: session,
                                  environment: environment(session)) == nil, "no stop item is given after it has stopped")
        session.invalidate()
        await session.shutdown()
    }

    @Test("left sidebar session row: when the active pane runs sleep a \"Stop\" is given, clicking it stops that session's pane")
    func sidebarStop() async throws {
        let h = try Harness()
        defer { h.kill() }
        let (session, _) = try await connect(h, cwd: h.outside)
        try h.cli(["new-session", "-d", "-s", "web", "-c", h.project])
        let webPane = try h.cli(["list-panes", "-t", "=web:", "-F", "#{pane_id}"])
        try await occupy(h, session, pane: webPane)
        let web = try #require(session.model.sessions.first { $0.name == "web" })
        let overlays = OverlayCoordinator()   // the action closure holds it weakly: it must be kept
        let actions = overlays.sessionMenuActions(session, scripts: environment(session))
        let stop = try #require(actions.stopForeground(web.sessionID))
        stop.action?()

        #expect(await poll {
            ProcessCategory.classify(command: try h.cli(["display", "-p", "-t", webPane, "#{pane_current_command}"])) == .idleShell
        })
        #expect(await poll { session.model.selectedSessionID == web.sessionID }, "should switch to web")
        session.invalidate()
        await session.shutdown()
    }

    @Test("pane running an editor category: the submenu is greyed out and no stop is given; even forcibly calling the action types nothing in")
    func blockedDoesNothing() async throws {
        let h = try Harness()
        defer { h.kill() }
        let (session, id) = try await connect(h, cwd: h.project)
        try await occupy(h, session, pane: id)
        let overlays = OverlayCoordinator()
        let env = environment(session) { $0 == "sleep" ? .editor : ProcessCategory.classify(command: $0) }
        let info = try await pane(session, id)
        #expect(overlays.stopItem(pane: info, session: session, environment: env) == nil)
        let item = try #require(overlays.packageScriptsItem(directory: h.project, pane: info,
                                                            session: session, environment: env))
        let submenu = try #require(item.submenu)
        #expect(submenu.filter { !$0.isSeparator }.allSatisfy { !$0.enabled })
        submenu.last?.action?()

        #expect(overlays.scriptStop == nil)
        try await Task.sleep(for: .milliseconds(500))
        #expect(try !h.cli(["capture-pane", "-p", "-t", id]).contains("npm run where"))
        session.invalidate()
        await session.shutdown()
    }
}
