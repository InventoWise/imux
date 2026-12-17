import CommandBook
import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore

@Suite("starting from zero sessions", .serialized, .tmux(.session))
@MainActor
struct BootstrapTests {
    private struct Harness {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux: String
        init() throws { tmux = try TmuxDiscovery.find().path }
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
            return String(decoding: data, as: UTF8.self)
        }
        func kill() { _ = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux) }
    }

    @Test("bootstrap environment: adds LC_CTYPE when there is no UTF-8; when already UTF-8 not a byte is touched")
    func environment() {
        #expect(TmuxBootstrap.environment(from: ["PATH": "/usr/bin"])["LC_CTYPE"] == "en_US.UTF-8")
        #expect(TmuxBootstrap.environment(from: ["LANG": "zh_CN.UTF-8"]) == ["LANG": "zh_CN.UTF-8"])
    }

    @Test("arguments: -s, -c, -n are format-escaped; argv form, no shell quoting needed")
    func arguments() {
        #expect(TmuxBootstrap.arguments(socketName: "s", sessionName: "a#b", cwd: "/x#y", windowName: "w")
                == ["-L", "s", "new-session", "-d", "-P", "-F", "#{session_name}",
                    "-s", "a##b", "-c", "/x##y", "-n", "w"])
        #expect(!TmuxBootstrap.arguments(socketName: "s", sessionName: nil, cwd: "/", windowName: "w")
                .contains("-s"))
    }

    @Test("server does not exist: bootstrap and connect; two commands without an origin each get a session named after the command; the server declares UTF-8")
    func bootstrapsFromNothing() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try? await session.start()
        guard case .noSessions = session.model.status else {
            Issue.record("Precondition: should be noSessions when the server does not exist, got \(session.model.status)")
            return
        }
        let a = ["sleep", String(Int.random(in: 600_000...649_999))]
        let b = ["sleep", String(Int.random(in: 650_000...699_999))]
        let items = [a, b].map { argv -> LaunchItem in
            let command = argv.joined(separator: " ")
            return LaunchItem(entryID: UUID(), command: command, cwd: NSTemporaryDirectory(),
                              windowName: LaunchPlanner.windowName(for: command), session: nil)
        }

        let outcomes = await session.bootstrapAndLaunch(items)

        for item in items {
            guard case .launched = outcomes[item.entryID] else {
                Issue.record("\(item.command) should start successfully, got \(String(describing: outcomes[item.entryID]))")
                return
            }
        }
        guard case .connected = session.model.status else {
            Issue.record("Should be connected after bootstrap")
            return
        }
        _ = try await waitForProcess(argv: a)
        _ = try await waitForProcess(argv: b)
        #expect(Set(session.model.sessions.map(\.name)) == Set(items.map(\.windowName)))
        let pairs = try harness.cli(["show-environment", "-g"]).split(separator: "\n")
            .compactMap { line -> (String, String)? in
                let parts = line.split(separator: "=", maxSplits: 1)
                return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
            }
        let environment = Dictionary(pairs, uniquingKeysWith: { first, _ in first })
        #expect(TmuxLocale.effectiveCType(in: environment).map(TmuxLocale.declaresUTF8) == true)
        session.invalidate()
        await session.shutdown()
    }

    /// With zero sessions the user used to have to type `tmux new` in a terminal (§53 Case 0). Now the terminal area's
    /// "New Session" button starts one directly: in the home directory, starting the server with the UTF-8-patched environment, then connects.
    @Test("zero sessions: create one in the app and connect, the working directory is the home directory")
    func createsFirstSessionInApp() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try? await session.start()
        guard case .noSessions = session.model.status else {
            Issue.record("Precondition: should be noSessions when the server does not exist, got \(session.model.status)")
            return
        }

        await session.createFirstSession()

        guard case .connected = session.model.status else {
            Issue.record("Should be connected after creating, got \(session.model.status)")
            return
        }
        #expect(session.model.sessions.count == 1)
        let path = try harness.cli(["display-message", "-p", "#{pane_current_path}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                == URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path)
        session.invalidate()
        await session.shutdown()
    }
}
