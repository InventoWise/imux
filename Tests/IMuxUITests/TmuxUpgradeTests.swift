import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore
@testable import TmuxRender

@Suite("New tmux version: Homebrew state and upgrade command")
struct TmuxUpgradeCommandTests {
    /// Fields taken from the real output of `brew info --json=v2 tmux` on this machine (2026-10-18, Homebrew has 3.8, 3.6a installed), with irrelevant fields removed.
    static let brewInfo = """
    {"formulae":[{"name":"tmux","versions":{"stable":"3.8","head":"HEAD","bottle":true},"revision":0,
    "installed":[{"version":"3.6a","installed_as_dependency":false,"installed_on_request":true}],
    "pinned":false,"outdated":true}],"casks":[]}
    """

    @Test("Parse brew info: installed version, latest version, whether it can be upgraded (not if pinned)")
    func parse() throws {
        let status = try #require(TmuxBrewStatus.parse(Data(Self.brewInfo.utf8)))
        #expect(status == TmuxBrewStatus(installed: "3.6a", latest: "3.8", outdated: true, pinned: false))
        #expect(status.canUpgrade)
        let pinned = Self.brewInfo.replacingOccurrences(of: "\"pinned\":false", with: "\"pinned\":true")
        #expect(TmuxBrewStatus.parse(Data(pinned.utf8))?.canUpgrade == false)
        #expect(TmuxBrewStatus.parse(Data("Error: No available formula".utf8)) == nil)
    }

    @Test("Recognize tmux only under the two Homebrew prefixes")
    func brewLocation() {
        let all: (String) -> Bool = { _ in true }
        #expect(TmuxUpgradeCommand.brew(forTmux: "/opt/homebrew/bin/tmux", isExecutable: all) == "/opt/homebrew/bin/brew")
        #expect(TmuxUpgradeCommand.brew(forTmux: "/usr/local/bin/tmux", isExecutable: all) == "/usr/local/bin/brew")
        #expect(TmuxUpgradeCommand.brew(forTmux: "/opt/local/bin/tmux", isExecutable: all) == nil)
        #expect(TmuxUpgradeCommand.brew(forTmux: "/opt/homebrew/bin/tmux", isExecutable: { _ in false }) == nil)
    }

    @Test("Creating the session and setting remain-on-exit are in one command; brew is not allowed to delete the old version")
    func createCommand() {
        let line = TmuxUpgradeCommand.create(brew: "/opt/homebrew/bin/brew")
        #expect(line.hasPrefix("new-session -d -s imux-upgrade-tmux "))
        #expect(line.contains("-e HOMEBREW_NO_INSTALL_CLEANUP=1"))
        #expect(line.contains("'/opt/homebrew/bin/brew' upgrade tmux"))
        #expect(line.hasSuffix(" ; set-option -p -t =imux-upgrade-tmux: remain-on-exit on"))
    }

    @Test("pane_dead reply: 0 = still running; 1 + exit code")
    func exitStatus() {
        #expect(TmuxUpgradeCommand.exitStatus("0 ") == nil)
        #expect(TmuxUpgradeCommand.exitStatus("1 0\n") == 0)
        #expect(TmuxUpgradeCommand.exitStatus("1 3") == 3)
    }
}

/// Run the whole flow on an isolated server with a fake brew: never touches the real tmux on this machine.
@Suite("tmux upgrade: run in a visible session", .serialized, .tmux(.tmuxSetup))
@MainActor
struct TmuxUpgradeFlowTests {
    final class NullSink: TerminalSink {
        func feed(_ bytes: [UInt8]) {}
        func resize(cols: Int, rows: Int) {}
    }

    private func fakeBrew(exitCode: Int32) throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("imux-fake-brew-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("brew")
        try "#!/bin/sh\necho \"fake brew $*\"\nsleep 1\nexit \(exitCode)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    private func run(exitCode: Int32) async throws -> (TmuxUpgrade, [String], String?, String?) {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux = try TmuxDiscovery.find().path
        defer { _ = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux) }
        let setup = Process()
        setup.executableURL = URL(fileURLWithPath: tmux)
        setup.arguments = ["-L", socket, "new-session", "-d", "-s", "work", "-x", "80", "-y", "24"]
        try setup.run()
        setup.waitUntilExit()

        let session = IMuxSession(socketName: socket, tmuxPath: tmux)
        session.bind(sink: NullSink())
        try await session.start()
        defer { session.invalidate(); Task { await session.shutdown() } }
        let work = try #require(session.model.sessions.first)
        try await session.select(sessionID: work.sessionID)

        let brew = try fakeBrew(exitCode: exitCode)
        let upgrade = TmuxUpgrade(session: session, locateBrew: { brew })
        var started = false
        upgrade.onStart = { started = true }
        await upgrade.upgrade()
        #expect(started)
        await session.refreshSnapshot()
        let names = session.model.sessions.map(\.name).sorted()
        let selected = session.model.selectedSessionID
        return (upgrade, names, selected, work.sessionID)
    }

    @Test("Success: close the upgrade session and return to the original session")
    func success() async throws {
        let (upgrade, names, selected, work) = try await run(exitCode: 0)
        #expect(upgrade.state != .running)
        if case .failed = upgrade.state { Issue.record("should not fail: \(upgrade.state)") }
        #expect(names == ["work"])
        #expect(selected == work)
    }

    @Test("Failure: leave the upgrade session for the user to see, and record the exit code")
    func failure() async throws {
        let (upgrade, names, _, _) = try await run(exitCode: 3)
        #expect(upgrade.state == .failed(exitCode: 3))
        #expect(names == ["imux-upgrade-tmux", "work"])
    }
}
