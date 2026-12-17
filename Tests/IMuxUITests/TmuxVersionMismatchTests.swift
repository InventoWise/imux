import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// The client and the running server have different versions (`TmuxVersionMismatch`). The outputs below were all captured on an isolated socket on 2026-10-18
/// from real runs: a source-built tmux 3.3a and Homebrew's 3.6a serving as each other's server / client.
@Suite("tmux version mismatch: detection and way out")
@MainActor
struct TmuxVersionMismatchTests {
    /// Three groups of input:
    /// - Current format: the second field is `pid:start_time`, and the whole field is the server identity (auto-backup uses it to recognize the server;
    ///   `3.6a 21918:1792338814 x` was captured on 3.6a), and the pid is still read from before the colon;
    /// - Old-format compatibility: the second field is only a pid, and the identity is the pid; when the session timestamp is empty, still pick by most recent attach
    ///   (the sample is `list-sessions` from a 3.6a client against a 3.3a server);
    /// - Empty output: no server / no session, all nil.
    @Test("list-sessions also asks for the server's version, pid, and identity, and picks the session by most recent attach",
          arguments: [
              ("3.6a 21918:1792338814 1760000000 x\n",
               BootstrapProbe(serverVersion: "3.6a", serverPID: 21918, serverIdentity: "21918:1792338814", session: "x")),
              ("3.3a 19599  my sess\n",
               BootstrapProbe(serverVersion: "3.3a", serverPID: 19599, serverIdentity: "19599", session: "my sess")),
              ("", BootstrapProbe()),
          ])
    func probeParses(output: String, expected: BootstrapProbe) {
        #expect(BootstrapProbe.parse(output) == expected)
    }

    @Test("Only a stderr that says nothing meaningful counts as a mismatch; no server running does not")
    func incompatibleReply() {
        #expect(TmuxVersionMismatch.isIncompatibleReply("server exited unexpectedly\n"))
        #expect(!TmuxVersionMismatch.isIncompatibleReply("no server running on /private/tmp/tmux-501/imux-vmm-q\n"))
        #expect(!TmuxVersionMismatch.isIncompatibleReply(""))
    }

    @Test("Candidates: the server's own executable first, newer Cellar versions first, deduplicated, only executables kept")
    func candidates() {
        let list = MatchingTmuxFinder.candidates(
            serverExecutable: "/opt/homebrew/Cellar/tmux/3.5a/bin/tmux",
            cellarVersions: { $0 == "/opt/homebrew/Cellar/tmux" ? ["3.5a", "3.6a"] : [] },
            isExecutable: { $0.hasPrefix("/opt/homebrew/") })
        #expect(list == ["/opt/homebrew/Cellar/tmux/3.5a/bin/tmux",
                         "/opt/homebrew/Cellar/tmux/3.6a/bin/tmux",
                         "/opt/homebrew/bin/tmux"])
    }

    @Test("Server version known: find a candidate with the same version that is not the current one")
    func findsSameVersion() {
        let versions = ["/new": "3.6a", "/link": "3.6a", "/old": "3.3a"]
        let finder = MatchingTmuxFinder(version: { versions[$0] }, probe: { _ in nil },
                                        resolve: { $0 == "/link" ? "/new" : $0 })
        let mismatch = TmuxVersionMismatch(clientPath: "/new", clientVersion: "3.6a",
                                           serverVersion: "3.3a", matchingTmux: nil)
        #expect(finder.complete(mismatch, candidates: ["/link", "/old"]).matchingTmux == "/old")
        #expect(finder.complete(mismatch, candidates: ["/link"]).matchingTmux == nil)
    }

    @Test("Server version unknown: ask candidates with a different version one by one, and the first one that responds gives the server version")
    func probesWhenServerUnknown() {
        let versions = ["/old": "3.3a", "/also-old": "3.3a", "/a": "3.5a", "/b": "3.6a"]
        let finder = MatchingTmuxFinder(
            version: { versions[$0] },
            probe: { $0 == "/b" ? BootstrapProbe.parse("3.6a 42 1 s\n") : nil },
            resolve: { $0 })
        let mismatch = TmuxVersionMismatch(clientPath: "/old", clientVersion: "3.3a",
                                           serverVersion: nil, matchingTmux: nil)
        let completed = finder.complete(mismatch, candidates: ["/also-old", "/a", "/b"])
        #expect(completed.matchingTmux == "/b")
        #expect(completed.serverVersion == "3.6a")
        #expect(completed.serverTool == "/b")
    }

    @Test("The one that can send commands to the server: use the matching one if any; if the server version can be asked, the current one will do; otherwise offer no restart")
    func serverTool() {
        var mismatch = TmuxVersionMismatch(clientPath: "/new", clientVersion: "3.6a",
                                           serverVersion: "3.3a", matchingTmux: nil)
        #expect(mismatch.serverTool == "/new")
        mismatch.matchingTmux = "/old"
        #expect(mismatch.serverTool == "/old")
        let unreachable = TmuxVersionMismatch(clientPath: "/old", clientVersion: "3.3a",
                                              serverVersion: nil, matchingTmux: nil)
        #expect(unreachable.serverTool == nil)
    }

    @Test("Restart list: foreground programs merged by session, deduplicated, order kept (captured from real list-panes -a)")
    func restartPlan() {
        let plan = ServerRestartPlan.parse("zsh\tmy sess\nsleep\tmy sess\nsleep\tmy sess\nzsh\tother\n", tool: "/t")
        #expect(plan.sessions == [.init(session: "my sess", commands: ["zsh", "sleep"]),
                                  .init(session: "other", commands: ["zsh"])])
    }

    @Test("The restart list on the About page comes from the snapshot: foreground programs merged by session, deduplicated, order kept, and sessions without panes are also listed")
    func restartPlanFromSnapshot() {
        func pane(_ sid: String, _ pid: String, _ command: String) -> TmuxPaneInfo {
            TmuxPaneInfo(sessionID: sid, windowID: "@0", paneID: pid, index: 0, isActive: true,
                         width: 80, height: 24, currentPath: "/", currentCommand: command, title: "",
                         cursorX: 0, cursorY: 0, alternateOn: false, wrap: true, cursorVisible: true,
                         insertMode: false, applicationCursorKeys: false, applicationKeypad: false,
                         originMode: false, scrollRegion: 0...23, savedCursorX: nil, savedCursorY: nil,
                         mouseMode: .off, mouseSGR: false, left: 0, top: 0, right: 79, bottom: 23)
        }
        let snapshot = TmuxSnapshot(
            sessions: [TmuxSessionInfo(sessionID: "$0", name: "api", attachedClients: 1, activity: 0),
                       TmuxSessionInfo(sessionID: "$1", name: "web", attachedClients: 0, activity: 0),
                       TmuxSessionInfo(sessionID: "$2", name: "empty", attachedClients: 0, activity: 0)],
            windows: [],
            panes: [pane("$0", "%0", "node"), pane("$1", "%1", "zsh"), pane("$0", "%2", "ssh"), pane("$0", "%3", "node")])
        let plan = ServerRestartPlan.from(snapshot, tool: "/t")
        #expect(plan.sessions == [.init(session: "api", commands: ["node", "ssh"]),
                                  .init(session: "web", commands: ["zsh"]),
                                  .init(session: "empty", commands: [])])
    }

    @Test("Recovery page: states both versions; when it can restart, explains the consequence; when it cannot, tells the user to end it in a terminal")
    func prompt() throws {
        let known = TmuxVersionMismatch(clientPath: "/opt/homebrew/bin/tmux", clientVersion: "3.6a",
                                        serverVersion: "3.3a", matchingTmux: nil)
        let prompt = try #require(RecoveryPrompt(status: .versionMismatch(known)))
        #expect(prompt.detail.contains("3.6a") && prompt.detail.contains("3.3a"))
        #expect(prompt.versionMismatch == known)
        #expect(!prompt.offersNewSession)
        #expect(prompt.retryTitle == "Check Again")

        let unknown = TmuxVersionMismatch(clientPath: "/opt/old/tmux", clientVersion: "3.3a",
                                          serverVersion: nil, matchingTmux: nil)
        let advice = TmuxVersionMismatchAdvice(unknown)
        #expect(advice.detail.contains("/opt/old/tmux"))
        #expect(advice.note.contains("kill-server"))
        #expect(TmuxVersionMismatchAdvice(known).note != advice.note)

        #expect(SidebarEmptyState(status: .versionMismatch(known)).title == "tmux versions don't match")
    }
}

/// End to end: really start an old-version server. It needs a tmux of a version different from Homebrew's, so it is skipped by default:
/// `MUX_OLD_TMUX=<path to the old tmux> swift test --filter TmuxVersionMismatchAcceptance`
/// (the old version can be built from the tmux GitHub release source: `./configure --disable-utf8proc && make`).
@Suite("tmux version mismatch: end to end", .serialized, .tmux(.tmuxSetup),
       .enabled(if: ProcessInfo.processInfo.environment["MUX_OLD_TMUX"] != nil))
@MainActor
struct TmuxVersionMismatchAcceptanceTests {
    private let old = ProcessInfo.processInfo.environment["MUX_OLD_TMUX"] ?? ""
    private let socket = "imux-ui-\(UUID().uuidString.prefix(8))"

    private func startServer(with tmux: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tmux)
        process.arguments = ["-L", socket, "-f", "/dev/null", "new-session", "-d", "-s", "my sess", "-x", "80", "-y", "24"]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    private func tearDown(_ session: IMuxSession, tmux: String) async {
        session.invalidate()
        await session.shutdown()
        #expect(TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux).isEmpty)
    }

    @Test("Old server + new client: reports both versions and finds the server's own copy; it can connect with that")
    func oldServerNewClient() async throws {
        let current = try TmuxDiscovery.find()
        let oldVersion = try TmuxDiscovery.readVersion(at: old)
        try #require(oldVersion != current.version)
        try startServer(with: old)
        let session = IMuxSession(socketName: socket, tmuxPath: current.path)
        try? await session.start()
        guard case .versionMismatch(let mismatch) = session.model.status else {
            Issue.record("status is \(session.model.status)")
            await tearDown(session, tmux: current.path)
            return
        }
        #expect(mismatch.serverVersion == oldVersion && mismatch.clientVersion == current.version)
        #expect(mismatch.matchingTmux.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
                == URL(fileURLWithPath: old).resolvingSymlinksInPath().path)
        let plan = await session.serverRestartPlan(tool: try #require(mismatch.serverTool))
        #expect(plan?.sessions.map(\.session) == ["my sess"])

        await session.useTmux(try #require(mismatch.matchingTmux), version: mismatch.serverVersion)
        guard case .connected = session.model.status else {
            Issue.record("after using the matching tmux the status is \(session.model.status)")
            await tearDown(session, tmux: current.path)
            return
        }
        await tearDown(session, tmux: current.path)
    }

    @Test("Old server + new client: after confirming restart the server exits, back to no sessions")
    func restartServer() async throws {
        let current = try TmuxDiscovery.find()
        try startServer(with: old)
        let session = IMuxSession(socketName: socket, tmuxPath: current.path)
        try? await session.start()
        guard case .versionMismatch(let mismatch) = session.model.status,
              let plan = await session.serverRestartPlan(tool: try #require(mismatch.serverTool)) else {
            Issue.record("status is \(session.model.status)")
            await tearDown(session, tmux: current.path)
            return
        }
        await session.restartServer(plan)
        #expect(session.model.status == .noSessions)
        #expect(TmuxSocketReaper.processes(onSocket: socket).isEmpty)
        await tearDown(session, tmux: current.path)
    }

    @Test("New server + old client: no longer lands in \"No sessions\"; ask other tmux to find the server version")
    func newServerOldClient() async throws {
        let current = try TmuxDiscovery.find()
        try startServer(with: current.path)
        let session = IMuxSession(socketName: socket, tmuxPath: old)
        try? await session.start()
        guard case .versionMismatch(let mismatch) = session.model.status else {
            Issue.record("status is \(session.model.status)")
            await tearDown(session, tmux: current.path)
            return
        }
        #expect(mismatch.serverVersion == current.version)
        #expect(mismatch.matchingTmux != nil)
        await tearDown(session, tmux: current.path)
    }
}
