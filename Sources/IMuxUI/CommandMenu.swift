import AppKit

/// The items of the menu bar "Commands" menu (spec §8.1).
public enum CommandMenuAction: Int, CaseIterable, Sendable {
    case quickLaunch
    case addCommand
    /// Restart the commands lost with the terminal. After the banner is dismissed, this is the permanent entry (it covers the known limitation of banner slice 1).
    case restartLost
    /// Toggle the main area between the Runbook and the terminal (spec 2026-10-22-imux-runbook-main-view-design). The menu item is checked while the Runbook is open.
    case showCommands
    /// Save the running ones as a group (spec §7.2, §8.1).
    case saveRunningAsProject
    /// The Settings page. Hung on the app menu ("Settings… ⌘,", the macOS convention), not in the "Commands" menu; this outlet hands it to the coordinator.
    case settings
    /// Check for iMux updates (app menu, above "Settings…"). Unavailable in development builds.
    case checkForUpdates
}

/// The target of the menu items. The menu is built on the AppKit side (`installMinimalMainMenu`) and cannot reach objects in the views, so it goes through
/// the static outlets of `CommandBookCoordinator`, the same pattern as `terminationHook`.
@MainActor
final class CommandMenuTarget: NSObject, NSMenuItemValidation {
    static let shared = CommandMenuTarget()

    @objc func perform(_ sender: NSMenuItem) {
        guard let action = CommandMenuAction(rawValue: sender.tag) else { return }
        CommandBookCoordinator.menuHandler?(action)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = CommandMenuAction(rawValue: menuItem.tag) else { return false }
        menuItem.state = (CommandBookCoordinator.menuChecked?(action) ?? false) ? .on : .off
        return CommandBookCoordinator.menuAvailability?(action) ?? false
    }
}

/// The "Commands" menu (spec §8.1): makes quick launch, the command panel, adding a command, saving as a group and restarting lost commands discoverable (HIG).
///
/// Showing ⇧⌘K on the menu item is only for discoverability; the key itself is still dispatched by the `PaneShortcut` local monitor (repo convention). The local monitor
/// runs **before** event dispatch and returns nil once it claims the event, so the menu's key equivalent never receives this keypress and nothing fires twice.
@MainActor
func makeCheckForUpdatesMenuItem() -> NSMenuItem {
    let item = NSMenuItem(title: L10n.tr("Check for iMux Updates…", comment: "App menu"), action: #selector(CommandMenuTarget.perform(_:)),
                          keyEquivalent: "")
    item.target = CommandMenuTarget.shared
    item.tag = CommandMenuAction.checkForUpdates.rawValue
    return item
}

@MainActor
func makeSettingsMenuItem() -> NSMenuItem {
    let item = NSMenuItem(title: L10n.tr("Settings…", comment: "App menu"), action: #selector(CommandMenuTarget.perform(_:)), keyEquivalent: ",")
    item.keyEquivalentModifierMask = [.command]
    item.target = CommandMenuTarget.shared
    item.tag = CommandMenuAction.settings.rawValue
    return item
}

@MainActor
func makeCommandMenuItem() -> NSMenuItem {
    let menu = NSMenu(title: L10n.tr("Runbook", comment: "Sidebar tab: saved commands"))
    func add(_ title: String, _ action: CommandMenuAction, key: String = "",
             modifiers: NSEvent.ModifierFlags = []) {
        let item = NSMenuItem(title: title, action: #selector(CommandMenuTarget.perform(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = CommandMenuTarget.shared
        item.tag = action.rawValue
        menu.addItem(item)
    }
    add(L10n.tr("Quick Launch…", comment: "Runbook menu"), .quickLaunch, key: "k", modifiers: [.command, .shift])
    // ⇧⌘R is only for discoverability; the key is claimed by the `PaneShortcut` local monitor (same as ⇧⌘K).
    add(L10n.tr("Show Runbook", comment: "Runbook menu"), .showCommands, key: "r", modifiers: [.command, .shift])
    add(L10n.tr("Add Command…", comment: "Command panel menu"), .addCommand)
    menu.addItem(.separator())
    add(L10n.tr("Save Running Commands as Project…", comment: "Command panel menu"), .saveRunningAsProject)
    add(L10n.tr("Restart Commands Lost with the Terminal…", comment: "Runbook menu"), .restartLost)
    let item = NSMenuItem()
    item.submenu = menu
    return item
}
