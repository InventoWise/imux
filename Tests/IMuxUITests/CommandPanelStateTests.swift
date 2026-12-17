import AppKit
import CommandBook
import Foundation
import Testing
@testable import IMuxUI

private struct NoProcessProbe: ProcessProbe {
    func summaries() throws -> [ProcessSummary] { [] }
    func details(pid: Int32) -> ProcessDetails? { nil }
}

@Suite("runbook: main area switch, sidebar, menu")
@MainActor
struct CommandPanelStateTests {
    let now = Date(timeIntervalSince1970: 1_789_900_000)

    private func coordinator(defaults: UserDefaults? = nil) -> CommandBookCoordinator {
        CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(), probe: NoProcessProbe(),
                               now: { self.now }, panelDefaults: defaults)
    }

    @Test("the runbook takes the main area: closed by default, not persisted; old keys SidebarTab / CommandPanelOpen are not read, written or deleted")
    func runbookIsRuntimeOnly() throws {
        let suite = "imux-panel-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }   // same as GroupMembershipTests: leave no file in the preferences directory
        defaults.set("commands", forKey: "SidebarTab")
        defaults.set(true, forKey: "CommandPanelOpen")
        let first = coordinator(defaults: defaults)
        #expect(!first.session.isRunbookOpen, "an old version stopping on the \"Command\" tab does not matter: the main area defaults to the terminal")
        #expect(first.runbookScope == .frequent, "defaults to \"Frequent\"")
        first.runbookScope = .projects
        first.showRunbook()
        #expect(first.session.isRunbookOpen)
        #expect(first.runbookScope == .projects, "after closing and reopening it stays on the original scope")
        #expect(coordinator(defaults: defaults).runbookScope == .frequent, "the scope is not persisted")
        #expect(!coordinator(defaults: defaults).session.isRunbookOpen, "the switch is not persisted")
        #expect(defaults.string(forKey: "SidebarTab") == "commands", "the old key is not written or deleted: rollback is possible")
        #expect(defaults.bool(forKey: "CommandPanelOpen"))
    }

    @Test("main area three-way choice: opening the runbook closes the port view, opening the port view closes the runbook, returning to the terminal closes both")
    func mainAreaIsExclusive() {
        let session = IMuxSession()
        session.openPorts(port: nil)
        #expect(session.ports.isPanelOpen && !session.isRunbookOpen && session.isTerminalHidden)
        session.toggleRunbook()
        #expect(session.isRunbookOpen && !session.ports.isPanelOpen)
        session.togglePorts()
        #expect(session.ports.isPanelOpen && !session.isRunbookOpen)
        session.openRunbook()
        session.toggleRunbook()
        #expect(!session.isRunbookOpen && !session.ports.isPanelOpen && !session.isTerminalHidden, "pressing again returns to the terminal")
        session.openRunbook()
        session.showTerminal()
        #expect(!session.isTerminalHidden)
        session.ports.closePanel()
    }

    @Test("open the port view from a port conflict: the port number goes into the pending filter text; opening without a port fills nothing")
    func openPortsFillsFilter() {
        let session = IMuxSession()
        session.openPorts(port: nil)
        #expect(session.ports.pendingFilter == nil)
        session.openPorts(port: 13000)
        #expect(session.ports.pendingFilter == "13000")
        #expect(session.ports.selectedPort == 13000)
        session.ports.closePanel()
    }

    @Test("count on the sidebar runbook row: only counts running, non-hidden ones")
    func sidebarRowCount() {
        var doc = CommandBookDocument()
        let a = doc.addManual(command: "pnpm dev", cwd: "/p", title: nil, now: now)
        let b = doc.addManual(command: "pnpm api", cwd: "/p", title: nil, now: now)
        _ = doc.addManual(command: "make", cwd: "/p", title: nil, now: now)
        doc.running.runs = [a, b].map { RunRecord(entryID: $0, run: RunIdentity(pid: 3, startedAt: now),
                                                   shell: RunIdentity(pid: 2, startedAt: now), origin: .manual) }
        #expect(RunbookRowState(isOpen: false, document: doc).runningCount == 2)
        _ = doc.hide(b)
        #expect(RunbookRowState(isOpen: false, document: doc).runningCount == 1)
    }

    @Test("sidebar width: default 300, clamped to 200…400, persisted only on release, unchanged after restart")
    func persistsWidth() throws {
        let suite = "imux-panel-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = coordinator(defaults: defaults)
        #expect(first.sidebarWidth == 300)
        first.setSidebarWidth(520)
        #expect(first.sidebarWidth == 400)
        first.setSidebarWidth(120)
        #expect(first.sidebarWidth == 200)
        first.setSidebarWidth(256.4)
        #expect(coordinator(defaults: defaults).sidebarWidth == 256)
        defaults.set(9999.0, forKey: CommandBookCoordinator.sidebarWidthKey)
        #expect(coordinator(defaults: defaults).sidebarWidth == 400, "the value on disk is clamped too")
        #expect(coordinator().sidebarWidth == 300)
    }

    @Test("menu: Show Runbook is always usable, checked when open; Save as Project needs a running command")
    func menu() throws {
        let coordinator = coordinator()
        #expect(!coordinator.isMenuActionAvailable(.saveRunningAsProject))
        coordinator.presentAdd()
        #expect(coordinator.isMenuActionAvailable(.showCommands), "the runbook can also be toggled while an edit sheet is open")
        coordinator.handleMenu(.showCommands)
        #expect(coordinator.session.isRunbookOpen)
        coordinator.start()
        defer { coordinator.stop() }
        #expect(CommandBookCoordinator.menuChecked?(.showCommands) == true)
        #expect(CommandBookCoordinator.menuChecked?(.quickLaunch) == false)
    }

    @Test("menu: with a running command, Save as Project opens the project editor")
    func saveRunningFromMenu() {
        let coordinator = coordinator()
        coordinator.store.update { doc in
            let id = doc.addManual(command: "pnpm dev", cwd: "/p", title: nil, now: now)
            doc.running.runs = [RunRecord(entryID: id, run: RunIdentity(pid: 3, startedAt: now),
                                          shell: RunIdentity(pid: 2, startedAt: now), origin: .manual)]
        }
        #expect(coordinator.isMenuActionAvailable(.saveRunningAsProject))
        coordinator.handleMenu(.saveRunningAsProject)
        #expect(coordinator.projectEditor?.items.count == 1)
    }
}
