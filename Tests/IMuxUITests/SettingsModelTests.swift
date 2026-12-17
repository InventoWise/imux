import CommandBook
import Foundation
import Testing
@testable import IMuxUI

private struct NoProcessProbe: ProcessProbe {
    func summaries() throws -> [ProcessSummary] { [] }
    func details(pid: Int32) -> ProcessDetails? { nil }
}

@Suite("Settings page")
@MainActor
struct SettingsModelTests {
    /// Temporary HOME: opening settings reads the shell integration state and must not read the developer's dotfiles.
    private func coordinator() -> CommandBookCoordinator {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("imux-settings-\(UUID().uuidString)")
        let installer = ShellIntegrationInstaller(home: home)
        return CommandBookCoordinator(session: IMuxSession(), store: CommandBookStore(), probe: NoProcessProbe(),
                                      makeShellInstaller: { installer })
    }

    @Test("App menu \"Settings… ⌘,\" opens settings; while open, clicking another page from the menu only switches the page, without reopening")
    func openAndSwitch() throws {
        let menuItem = makeSettingsMenuItem()
        #expect(menuItem.keyEquivalent == "," && menuItem.keyEquivalentModifierMask == [.command])
        let coordinator = coordinator()
        coordinator.handleMenu(.settings)
        let settings = try #require(coordinator.settings)
        #expect(settings.page == .general)
        coordinator.presentSettings(.about)
        #expect(coordinator.settings === settings)
        #expect(settings.page == .about)
        // While settings is open other overlays do not open (only one overlay at a time)
        #expect(!coordinator.isMenuActionAvailable(.addCommand))
        #expect(coordinator.isMenuActionAvailable(.settings))
    }

    @Test("Left-column group titles keep their order")
    func groupOrder() throws {
        let coordinator = coordinator()
        coordinator.presentSettings()
        let settings = try #require(coordinator.settings)
        #expect(settings.groups.map(\.title) == ["iMux", "Terminal"])
    }

    /// "update": the version and new-version check are both in "About iMux", not on a separate page, and searching "update" must find it.
    @Test("Left-column search: filter by title and keyword (case-insensitive); empty when nothing matches",
          arguments: [("zsh", [SettingsPage.shellIntegration]), ("TMUX", [.about]), ("theme", [.general]),
                      ("language", [.general]), ("update", [.about]), ("没有这一项", [])])
    func search(query: String, pages: [SettingsPage]) throws {
        let coordinator = coordinator()
        coordinator.presentSettings()
        let settings = try #require(coordinator.settings)
        settings.query = query
        #expect(settings.groups.flatMap(\.pages) == pages)
    }

    @Test("General -> Appearance: a change is handed to the coordinator and read back when settings is reopened")
    func appearance() throws {
        let coordinator = coordinator()
        coordinator.presentSettings()
        let settings = try #require(coordinator.settings)
        #expect(settings.appearance == .system)
        settings.appearance = .dark
        #expect(coordinator.appearance == .dark)
        coordinator.settings = nil
        coordinator.presentSettings()
        #expect(coordinator.settings?.appearance == .dark)
        coordinator.appearance = .system
    }

    @Test("General -> Language: a change is handed to the coordinator; a restart prompt only if it differs from the launch-time one; \"Restart Now\" is not offered in tests")
    func language() throws {
        let coordinator = coordinator()
        coordinator.presentSettings()
        let settings = try #require(coordinator.settings)
        #expect(settings.language == .system && !settings.languageNeedsRestart)
        settings.language = .simplifiedChinese
        #expect(coordinator.language == .simplifiedChinese)
        #expect(settings.languageNeedsRestart)
        #expect(settings.onRelaunch == nil)
        settings.language = .system
        #expect(!settings.languageNeedsRestart)
    }

    @Test("The language is stored in this app's domain as AppleLanguages; following the system = deleting it")
    func languageStorage() throws {
        let suite = "imux-language-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AppLanguage.stored(in: defaults, bundleID: suite) == .system)
        AppLanguage.simplifiedChinese.store(in: defaults)
        #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["zh-Hans"])
        #expect(AppLanguage.stored(in: defaults, bundleID: suite) == .simplifiedChinese)
        AppLanguage.english.store(in: defaults)
        #expect(AppLanguage.stored(in: defaults, bundleID: suite) == .english)
        AppLanguage.system.store(in: defaults)
        #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] == nil)
        #expect(AppLanguage.system.title == "System")
    }

    @Test("The restart criterion follows the language actually in use: when launched into English with -AppleLanguages, choosing Chinese or following a Chinese system must both prompt a restart")
    func restartJudgedByEffectiveLanguage() {
        let about = SettingsAboutInfo(appVersion: "0", tmuxPath: nil, tmuxVersion: nil, socketName: "default")
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("imux-lang-\(UUID().uuidString)")
        let shell = ShellIntegrationModel(installer: ShellIntegrationInstaller(home: home), detectedShell: nil, hookSeen: { false })
        let settings = SettingsModel(page: .general, shellIntegration: shell, language: .simplifiedChinese,
                                     launchLanguage: .english, systemLanguage: .simplifiedChinese, about: about)
        #expect(settings.languageNeedsRestart, "Chinese is stored, English is actually in use")
        settings.language = .system
        #expect(settings.languageNeedsRestart, "following the system = Chinese, English is actually in use")
        settings.language = .english
        #expect(!settings.languageNeedsRestart)
        #expect(AppLanguage.system.resolved(system: .english) == .english)
    }
}
