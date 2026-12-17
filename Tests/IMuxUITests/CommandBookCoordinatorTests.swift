import CommandBook
import Foundation
import Testing
@testable import IMuxUI

/// Empty probe: nested in a `@MainActor` suite it would inherit isolation and could not satisfy `ProcessProbe: Sendable`.
private struct EmptyProbe: ProcessProbe {
    func summaries() throws -> [ProcessSummary] { [] }
    func details(pid: Int32) -> ProcessDetails? { nil }
}

@Suite("command notebook: banner and recovery page entry")
@MainActor
struct CommandBookCoordinatorTests {
    private func coordinator(lostAt: Date) -> CommandBookCoordinator {
        let store = CommandBookStore()
        store.update { doc in
            let run = RunIdentity(pid: 1, startedAtSeconds: 1)
            let key = ObservedKey(command: "pnpm dev", cwd: "/p")
            let entry = CommandEntry(id: UUID(), command: "pnpm dev", cwd: "/p", observed: key,
                                     origin: .external(terminal: "Wave"), needsCompletion: false,
                                     firstSeenAt: lostAt, lastSeenAt: lostAt, runCount: 1, lastRun: run)
            var record = RunRecord(entryID: entry.id, run: run, shell: run, origin: entry.origin)
            record.lostAt = lostAt
            record.lostReason = .terminal
            record.lastSeenAt = lostAt
            doc.entries = [entry]
            doc.running.lost = [record]
        }
        return CommandBookCoordinator(session: IMuxSession(), store: store, probe: EmptyProbe(),
                                      now: { lostAt.addingTimeInterval(5) })
    }

    @Test("banner shows on new losses; not again once dismissed")
    func bannerThenDismiss() {
        let coordinator = coordinator(lostAt: Date(timeIntervalSince1970: 10_000))
        #expect(coordinator.showsBanner)
        #expect(coordinator.offer?.headline == "1 command stopped when Wave quit")
        coordinator.dismissBanner()
        #expect(!coordinator.showsBanner)
    }

    @Test("recovery page gives one restore entry: without a backup there is no banner and it is \"Restart last running commands\"")
    func recoveryRestoreWithoutBackup() {
        let coordinator = coordinator(lostAt: Date(timeIntervalSince1970: 10_000))
        coordinator.session.model.setStatus(.noSessions)
        #expect(!coordinator.showsBanner, "no banner when there are no sessions, the entry moves to the recovery page")
        #expect(coordinator.recoveryRestore == .commands(1))
        coordinator.session.model.setStatus(.connecting)
        #expect(coordinator.recoveryRestore == nil)
    }

    @Test("with a backup only \"Restore the last sessions\" is offered, the list adds lost commands the backup did not cover, and Ignore still removes from the lost list")
    func recoveryRestoreMergesLostCommands() async throws {
        let coordinator = coordinator(lostAt: Date(timeIntervalSince1970: 10_000))
        let lostID = try #require(coordinator.store.document.running.lost.first?.entryID)
        coordinator.store.update { doc in
            doc.autoBackup = SessionBackup(server: "1:1", updatedAt: Date(timeIntervalSince1970: 10_000), sessions: [
                BackupSession(name: "api", path: "/p", windows: [BackupWindow(name: "zsh", cwd: "/p")]),
                BackupSession(name: "web", path: "/w", windows: [BackupWindow(name: "zsh", cwd: "/w")]),
            ])
        }
        coordinator.session.model.setStatus(.noSessions)
        #expect(coordinator.recoveryRestore == .sessions(2))
        await coordinator.performRecoveryRestore()
        let sheet = try #require(coordinator.launchSheet)
        #expect(sheet.offer.items.compactMap(\.session).filter { ["api", "web"].contains($0) }.count == 2)
        #expect(sheet.offer.items.contains { $0.entryID == lostID && $0.command == "pnpm dev" })
        sheet.ignore(try #require(sheet.offer.items.first { $0.entryID == lostID }))
        #expect(coordinator.store.document.running.lost.isEmpty)
    }

    @Test("ignoring one in the launch panel: removed from the lost list, the proposal and the sidebar card disappear with it")
    func ignoreForgetsLoss() throws {
        let coordinator = coordinator(lostAt: Date(timeIntervalSince1970: 10_000))
        coordinator.presentLaunchSheet()
        let sheet = try #require(coordinator.launchSheet)
        sheet.ignore(sheet.offer.items[0])
        #expect(coordinator.offer == nil)
        #expect(!coordinator.showsBanner)
    }
}
