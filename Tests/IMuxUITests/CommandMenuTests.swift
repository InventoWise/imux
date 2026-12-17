import AppKit
import CommandBook
import Foundation
import Testing
@testable import IMuxUI

private struct NoProcessProbe: ProcessProbe {
    func summaries() throws -> [ProcessSummary] { [] }
    func details(pid: Int32) -> ProcessDetails? { nil }
}

@Suite("menu bar \"Command\" menu")
@MainActor
struct CommandMenuTests {
    let now = Date(timeIntervalSince1970: 1_789_800_000)

    private func coordinator(withLoss: Bool) -> CommandBookCoordinator {
        let store = CommandBookStore()
        if withLoss {
            store.update { doc in
                let id = doc.addManual(command: "pnpm dev", cwd: "/p", title: nil, now: now)
                let run = RunIdentity(pid: 1, startedAtSeconds: 1)
                var record = RunRecord(entryID: id, run: run, shell: run, origin: .external(terminal: "Wave"))
                record.lostAt = now
                record.lostReason = .terminal
                record.lastSeenAt = now
                doc.running.lost = [record]
            }
        }
        return CommandBookCoordinator(session: IMuxSession(), store: store, probe: NoProcessProbe(),
                                      now: { self.now })
    }

    @Test("five menu items: Quick Launch is marked ⇧⌘K, Show Runbook is marked ⇧⌘R, the rest have no shortcut")
    func items() throws {
        let menu = try #require(makeCommandMenuItem().submenu)
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(menu.title == "Runbook")
        #expect(titles == ["Quick Launch…", "Show Runbook", "Add Command…", "Save Running Commands as Project…", "Restart Commands Lost with the Terminal…"])
        let quick = try #require(menu.items.first)
        #expect(quick.keyEquivalent == "k")
        #expect(quick.keyEquivalentModifierMask == [.command, .shift])
        let show = menu.items[1]
        #expect(show.keyEquivalent == "r")
        #expect(show.keyEquivalentModifierMask == [.command, .shift])
        #expect(menu.items.dropFirst(2).allSatisfy { $0.keyEquivalent.isEmpty })
    }

    @Test("Quick Launch: opened from the menu, clicking again does not close it")
    func quickLaunchOpensOnly() {
        let coordinator = coordinator(withLoss: false)
        coordinator.handleMenu(.quickLaunch)
        coordinator.handleMenu(.quickLaunch)
        #expect(coordinator.quickLaunch != nil)
    }

    @Test("Add Command: opens the add sheet")
    func addCommand() {
        let coordinator = coordinator(withLoss: false)
        coordinator.handleMenu(.addCommand)
        #expect(coordinator.editor?.mode == .add)
    }

    @Test("restart lost commands: available and opens the launch sheet when something is lost, also after the banner is dismissed; unavailable when nothing is lost")
    func restartLost() {
        let empty = coordinator(withLoss: false)
        #expect(!empty.isMenuActionAvailable(.restartLost))
        let lossy = coordinator(withLoss: true)
        lossy.dismissBanner()
        #expect(lossy.isMenuActionAvailable(.restartLost))
        lossy.handleMenu(.restartLost)
        #expect(lossy.launchSheet?.offer.items.count == 1)
        #expect(!lossy.isMenuActionAvailable(.addCommand), "a second sheet is not opened while one is already open")
    }
}
