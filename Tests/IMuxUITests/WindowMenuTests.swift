import Foundation
import TmuxTestSupport
import Testing
@testable import IMuxUI
@testable import TmuxCore

/// Right-click on the window child rows in the left column (spec 2026-10-24-imux-one-command-one-session-design §3): real tmux, isolated socket.
@Suite("Window child row right-click: rename, move to a separate session, close", .serialized, .tmux(.session))
@MainActor
struct WindowMenuTests {
    private struct Harness {
        let socket = "imux-ui-\(UUID().uuidString.prefix(8))"
        let tmux: String
        init() throws { tmux = try TmuxDiscovery.find().path }
        func cli(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmux)
            process.arguments = ["-L", socket] + args
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
        }
        func kill() { _ = TmuxSocketReaper.reap(socket: socket, tmuxPath: tmux) }
    }

    /// `api` has two windows: `zsh` and `pnpm drizzle:migrate-pr…` (the kind seen in the screenshot).
    private func connect(_ harness: Harness) async throws -> (IMuxSession, api: String, extra: String) {
        try harness.cli(["new-session", "-d", "-s", "api", "-x", "80", "-y", "24"])
        try harness.cli(["new-window", "-d", "-t", "api", "-n", "pnpm drizzle:migrate-pr…"])
        let session = IMuxSession(socketName: harness.socket, tmuxPath: harness.tmux)
        try await session.start()
        let api = try #require(session.model.sessions.first { $0.name == "api" }?.sessionID)
        let extra = try #require(session.model.tabs(in: api).first { $0.name.hasPrefix("pnpm") }?.windowID)
        return (session, api, extra)
    }

    @Test("Rename: # and quotes in the name are kept verbatim; a blank name is ignored")
    func rename() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let (session, api, extra) = try await connect(harness)

        await session.renameWindow(extra, to: "  ")
        #expect(session.model.tabs(in: api).first { $0.windowID == extra }?.name == "pnpm drizzle:migrate-pr…")
        await session.renameWindow(extra, to: "迁移 #1 \"prod\"")
        #expect(session.model.tabs(in: api).first { $0.windowID == extra }?.name == "迁移 #1 \"prod\"")
        session.invalidate()
        await session.shutdown()
    }

    @Test("Move to a separate session: the window moves over as is (the same window), the session name is sanitized, no placeholder window is left, and we switch to it")
    func moveToOwnSession() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let (session, api, extra) = try await connect(harness)

        await session.moveWindowToNewSession(extra)

        #expect(session.model.tabs(in: api).count == 1)
        let moved = try #require(session.model.sessions.first { $0.name == "pnpm drizzle_migrate-pr…" })
        #expect(session.model.tabs(in: moved.sessionID).map(\.windowID) == [extra])
        #expect(session.model.selectedWindowID == extra)
        session.invalidate()
        await session.shutdown()
    }

    @Test("Close: the window is gone, the session remains")
    func close() async throws {
        let harness = try Harness()
        defer { harness.kill() }
        let (session, api, extra) = try await connect(harness)

        await session.closeWindow(extra)

        #expect(session.model.tabs(in: api).map(\.windowID).contains(extra) == false)
        #expect(session.model.sessions.contains { $0.sessionID == api })
        session.invalidate()
        await session.shutdown()
    }
}
