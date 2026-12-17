import CommandBook
import Foundation
import Testing
import TmuxCore
@testable import IMuxUI

private struct NoProcessProbe: ProcessProbe {
    func summaries() throws -> [ProcessSummary] { [] }
    func details(pid: Int32) -> ProcessDetails? { nil }
}

@Suite("Terminal-area shell integration hint: connect / update / repair")
@MainActor
struct ShellIntegrationHintTests {
    private let exit = PaneExit(code: 0, epoch: 1)

    private func kind(_ status: ShellIntegrationInstaller.Status?, dismissed: Bool = false,
                      dismissedUpdate: Bool = false, _ exits: [PaneExit?]? = [nil]) -> ShellIntegrationHint? {
        ShellIntegrationHint.kind(status: status, dismissed: dismissed, dismissedUpdate: dismissedUpdate,
                                  paneExits: exits)
    }

    @Test("Connect: shown only if not dismissed + not installed on disk + there are panes and none has @imux_exit")
    func installRule() {
        #expect(kind(.notInstalled, [nil, nil]) == .install)
        // Any pane that has run the hook: in use, no hint
        #expect(kind(.notInstalled, [nil, exit]) == nil)
        // Not finished checking / unsupported shell
        #expect(kind(nil) == nil)
        // No snapshot, no panes: unknown, no hint
        #expect(kind(.notInstalled, nil) == nil)
        #expect(kind(.notInstalled, []) == nil)
        #expect(kind(.notInstalled, dismissed: true) == nil)
        // Current revision: no hint at all (for already-open shells that have not sourced it yet, the settings page explains how to make it take effect)
        #expect(kind(.installed(outdated: false)) == nil)
    }

    @Test("Update: an old hook revision triggers the hint, ignoring @imux_exit, unaffected by the dismissed mark of \"Connect\", and only this revision's dismissal counts")
    func updateRule() {
        #expect(kind(.installed(outdated: true), [exit]) == .update)
        #expect(kind(.installed(outdated: true), dismissed: true) == .update)
        #expect(kind(.installed(outdated: true), dismissedUpdate: true) == nil)
        #expect(kind(.partial) == .repair)
        #expect(kind(.partial, dismissed: true) == nil)
    }

    private func makeDefaults() -> UserDefaults {
        let name = "imux-hint-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("Dismissal is permanent: written to the injected UserDefaults, and a newly created coordinator can read it")
    func dismissPersists() {
        let defaults = makeDefaults()
        let first = CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(), probe: NoProcessProbe(),
                                           panelDefaults: defaults)
        #expect(!first.shellHintDismissed)
        first.dismissShellHint()
        let second = CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(), probe: NoProcessProbe(),
                                            panelDefaults: defaults)
        #expect(second.shellHintDismissed)
    }

    @Test("No installer injected (the default): the disk is not checked and there is never a hint")
    func inertByDefault() {
        let coordinator = CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(),
                                                 probe: NoProcessProbe())
        coordinator.refreshShellIntegrationStatus()
        #expect(coordinator.shellIntegrationStatus == nil)
        #expect(coordinator.shellHint == nil)
    }

    @Test("Injected temporary HOME: not installed -> .notInstalled; after installing, closing settings and re-checking -> .installed(outdated: false)")
    func refreshesFromDisk() async throws {
        // The criterion follows the login shell; if the test environment is neither zsh nor bash there is little to test.
        guard let shell = ShellIntegrationInstaller.detectLoginShell() else { return }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("imux-hint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let installer = ShellIntegrationInstaller(home: home)
        let coordinator = CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(),
                                                 probe: NoProcessProbe(), makeShellInstaller: { installer })
        coordinator.refreshShellIntegrationStatus()
        try await waitFor { coordinator.shellIntegrationStatus == .notInstalled }

        coordinator.presentShellIntegration()
        coordinator.settings?.shellIntegration.shell = shell
        coordinator.settings?.shellIntegration.install()
        coordinator.settings = nil
        try await waitFor { coordinator.shellIntegrationStatus == .installed(outdated: false) }
    }

    /// Install in the temporary HOME, then rewrite the hook file to an "old revision".
    private func outdatedInstall(_ shell: ShellIntegrationShell) throws -> (URL, ShellIntegrationInstaller) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("imux-hint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let installer = ShellIntegrationInstaller(home: home)
        try installer.install(shell)
        try Data("# old hook\n".utf8).write(to: installer.hookURL(shell))
        return (home, installer)
    }

    @Test("Old hook revision: the update window pops up after launch; Update Now -> the hook file is swapped to the current revision, rc unchanged, and the window moves to \"Update complete\"")
    func promptUpdates() async throws {
        guard let shell = ShellIntegrationInstaller.detectLoginShell() else { return }
        let (home, installer) = try outdatedInstall(shell)
        defer { try? FileManager.default.removeItem(at: home) }
        let rcBefore = try installer.installTargets(shell).map { try String(contentsOf: $0, encoding: .utf8) }
        let coordinator = CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(),
                                                 probe: NoProcessProbe(), panelDefaults: makeDefaults(),
                                                 makeShellInstaller: { installer })
        coordinator.refreshShellIntegrationStatus()
        try await waitFor { coordinator.shellUpdatePrompt != nil }
        #expect(coordinator.shellUpdatePrompt?.phase == .offer)
        #expect(coordinator.shellUpdatePrompt?.hookPath == "~/" + shell.hookRelativePath)
        #expect(coordinator.isShowingSheet)

        coordinator.acceptShellUpdate()
        try await waitFor { coordinator.shellUpdatePrompt?.isDone == true }
        #expect(coordinator.shellIntegrationStatus == .installed(outdated: false))
        #expect(coordinator.shellHint == nil)
        #expect(try String(contentsOf: installer.hookURL(shell), encoding: .utf8) == shell.hookFileContents)
        #expect(try installer.installTargets(shell).map { try String(contentsOf: $0, encoding: .utf8) } == rcBefore)
        coordinator.finishShellUpdate()
        #expect(coordinator.shellUpdatePrompt == nil)
    }

    @Test("Later: no pop-up again for this launch (not even on a re-check), and it pops up again next launch")
    func postponeAsksNextLaunch() async throws {
        guard let shell = ShellIntegrationInstaller.detectLoginShell() else { return }
        let (home, installer) = try outdatedInstall(shell)
        defer { try? FileManager.default.removeItem(at: home) }
        let defaults = makeDefaults()
        let first = CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(), probe: NoProcessProbe(),
                                           panelDefaults: defaults, makeShellInstaller: { installer })
        first.refreshShellIntegrationStatus()
        try await waitFor { first.shellUpdatePrompt != nil }
        first.postponeShellUpdate()
        first.refreshShellIntegrationStatus()
        try await Task.sleep(for: .milliseconds(300))
        #expect(first.shellUpdatePrompt == nil)

        let second = CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(), probe: NoProcessProbe(),
                                            panelDefaults: defaults, makeShellInstaller: { installer })
        second.refreshShellIntegrationStatus()
        try await waitFor { second.shellUpdatePrompt != nil }
    }

    @Test("Skip This Version: the fingerprint of this revision is stored, no pop-up next launch; the dismissed mark of \"Connect\" is unaffected")
    func skipVersionPersists() async throws {
        // Fingerprints are per shell: skipping this revision for zsh must not also skip it for bash.
        #expect(ShellIntegrationHint.fingerprint(.zsh) != ShellIntegrationHint.fingerprint(.bash))
        guard let shell = ShellIntegrationInstaller.detectLoginShell() else { return }
        let (home, installer) = try outdatedInstall(shell)
        defer { try? FileManager.default.removeItem(at: home) }
        let defaults = makeDefaults()
        let first = CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(), probe: NoProcessProbe(),
                                           panelDefaults: defaults, makeShellInstaller: { installer })
        first.refreshShellIntegrationStatus()
        try await waitFor { first.shellUpdatePrompt != nil }
        first.skipShellUpdateVersion()
        #expect(first.shellUpdatePrompt == nil)
        #expect(first.shellHint == nil)
        #expect(!first.shellHintDismissed)

        let second = CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(), probe: NoProcessProbe(),
                                            panelDefaults: defaults, makeShellInstaller: { installer })
        #expect(second.shellUpdateHintDismissedFor == ShellIntegrationHint.fingerprint(shell))
        second.refreshShellIntegrationStatus()
        try await waitFor { second.shellIntegrationStatus == .installed(outdated: true) }
        #expect(second.shellUpdatePrompt == nil)
    }

    @Test("Agreed once: no pop-up next launch, the old hook file is silently swapped to the current revision")
    func autoApplyAfterFirstConsent() async throws {
        guard let shell = ShellIntegrationInstaller.detectLoginShell() else { return }
        let (home, installer) = try outdatedInstall(shell)
        defer { try? FileManager.default.removeItem(at: home) }
        let defaults = makeDefaults()
        let first = CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(), probe: NoProcessProbe(),
                                           panelDefaults: defaults, makeShellInstaller: { installer })
        #expect(!first.shellHookAutoApply)
        first.refreshShellIntegrationStatus()
        try await waitFor { first.shellUpdatePrompt != nil }
        first.acceptShellUpdate()
        #expect(first.shellHookAutoApply)

        // The hook has a "new revision" again (simulated here by writing the old content back): once agreed, it does not ask.
        try await waitFor { first.shellUpdatePrompt?.isDone == true }
        try Data("# old hook\n".utf8).write(to: installer.hookURL(shell))
        let second = CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(), probe: NoProcessProbe(),
                                            panelDefaults: defaults, makeShellInstaller: { installer })
        #expect(second.shellHookAutoApply)
        second.refreshShellIntegrationStatus()
        try await waitFor { second.shellIntegrationStatus == .installed(outdated: false) }
        #expect(second.shellUpdatePrompt == nil)
        #expect(try String(contentsOf: installer.hookURL(shell), encoding: .utf8) == shell.hookFileContents)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { Issue.record("condition did not hold within 5 seconds"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
