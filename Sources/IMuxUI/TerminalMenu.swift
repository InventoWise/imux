import AppKit

/// The terminal-area right-click menu (owner decision, 2026-10-26): four groups by category, reusing the items of the file browser right-click menu.
///
/// When the foreground runs a program that Ctrl-C can stop, a separate group "Stop X (Ctrl-C)" sits at the very top (after the link group) (`OverlayCoordinator.stopItem`).
/// 0. When the mouse is on a URL (http / https) a "Link" group is added at the top: one item per browser on this computer that can open web pages
///    (app icon, the default browser first and marked "Default"), plus "Copy Link". ⌘-click on a URL = open with the default browser.
/// 1. Common commands: ls / ls -la / ls -lh on the pane's current directory (`FileCommands.commandGroups`; right in this directory, no cd).
///    Greyed out when the foreground is not an idle shell -- sending them would become input to the running program.
///    When the current directory has a package.json the same group gets a "package.json" submenu (`PackageScripts`); what happens when the pane is busy see `ScriptRunPolicy`.
/// 2. Command history: a submenu, the recent commands of this session (`SessionHistory`, the same data as the title bar's "Command History ⌄").
///    Choosing one = replace what is already typed on the command line, without Return (like the dropdown's double click, you can still edit before running); when the foreground is not a shell it only copies.
/// 3. Copy: copy the selection (greyed out with no selection), paste, copy relative / absolute path (`PathMenu`).
/// 4. Show in Finder.
enum TerminalMenu {
    /// How many entries the submenu lists: more becomes a whole screen, and scrolling through is worse than opening the title bar's dropdown search.
    static let historyLimit = 20
    /// Maximum characters one command shows in the submenu (middle truncation); a multi-line command is merged into one line.
    static let historyTitleLength = 60

    /// Things only the terminal view has at the moment of the right-click (`FocusClaimingTerminalView`).
    struct Pointer {
        /// Copy the selection; nil = no selection.
        var copySelection: (() -> Void)?
        var paste: () -> Void
        /// The URL under the mouse; nil = not on a URL.
        var link: URL?
    }

    struct Context {
        /// The pane's current directory (`#{pane_current_path}`); nil = not known yet, no directory-related items.
        var cwd: String?
        var sessionPath: String?
        /// The program running in the foreground; nil = idle at a shell prompt.
        var busyCommand: String?
        /// The scripts submenu of package.json in `cwd` (`OverlayCoordinator.packageScriptsItem`); nil = none.
        var packageScripts: BlockMenuItem? = nil
        /// "Stop X (Ctrl-C)" (`OverlayCoordinator.stopItem`); nil = idle, or the foreground program should not be stopped with Ctrl-C.
        var stop: BlockMenuItem? = nil
        /// Most recent first (the order of `SessionHistory.load`); nil = this session has no history context (the session name cannot be obtained).
        var history: [SessionHistory.Entry]?
        /// Copy the selection; nil = no selection.
        var copySelection: (() -> Void)?
        var paste: () -> Void
        /// The URL under the mouse and the browsers that can open it (`Browsers.installed`).
        var link: URL? = nil
        var browsers: [Browser] = []
        /// Open with a given browser (replaced in tests).
        var openLink: (URL, Browser) -> Void = Browsers.open
        /// Send a command into the pane to execute (clearing any half-typed input first).
        var run: (String) -> Void
        /// Replace a command into the command line, without Return.
        var insert: (String) -> Void
        /// When the foreground is not a shell history items become copy (replaced in tests, to avoid writing the real pasteboard).
        var copyText: (String) -> Void = PathMenu.copy
    }

    static func items(_ context: Context) -> [BlockMenuItem] {
        var groups: [[BlockMenuItem]] = []
        if let link = context.link { groups.append(linkGroup(link, context: context)) }
        // When something is running, the thing you most want is to stop it: a separate group at the very top.
        if let stop = context.stop { groups.append([stop]) }
        if let cwd = context.cwd {
            var commands = FileCommands.commandGroups(path: cwd, isDirectory: true, isText: false, terminalCwd: cwd,
                                                      enabled: context.busyCommand == nil, run: context.run)
            if let scripts = context.packageScripts { commands[commands.count - 1].append(scripts) }
            groups += commands
        }
        if let history = context.history {
            groups.append([historyItem(history, busy: context.busyCommand != nil, context: context)])
        }
        var clipboard = [
            BlockMenuItem(title: L10n.tr("Copy", comment: "Terminal menu"), enabled: context.copySelection != nil,
                          icon: "doc.on.doc") { context.copySelection?() },
            BlockMenuItem(title: L10n.tr("Paste", comment: "Terminal menu"), icon: "doc.on.clipboard", action: context.paste),
        ]
        if let cwd = context.cwd { clipboard += PathMenu.items(path: cwd, base: context.sessionPath) }
        groups.append(clipboard)
        if let cwd = context.cwd { groups.append([FileCommands.showInFinder(cwd)]) }
        return Array(groups.joined(separator: [BlockMenuItem.separator]))
    }

    private static func linkGroup(_ link: URL, context: Context) -> [BlockMenuItem] {
        var items = context.browsers.map { browser in
            BlockMenuItem(title: browser.isDefault
                              ? L10n.tr("Open in \(browser.name) (Default)", comment: "Terminal menu, link")
                              : L10n.tr("Open in \(browser.name)", comment: "Terminal menu, link"),
                          icon: "safari", image: Browsers.iconIfAvailable(browser)) { context.openLink(link, browser) }
        }
        items.append(BlockMenuItem(title: L10n.tr("Copy Link", comment: "Terminal menu, link"), icon: "link") {
            context.copyText(link.absoluteString)
        })
        return items
    }

    private static func historyItem(_ history: [SessionHistory.Entry], busy: Bool, context: Context) -> BlockMenuItem {
        let recent = history.prefix(historyLimit)
        var entries = recent.map { entry in
            BlockMenuItem(title: title(entry.command)) {
                if busy { context.copyText(entry.command) } else { context.insert(entry.command) }
            }
        }
        if entries.isEmpty {
            entries = [BlockMenuItem(title: L10n.tr("No commands yet", comment: "Terminal menu, history"),
                                     enabled: false, action: {})]
        }
        return BlockMenuItem(title: L10n.tr("Command History", comment: "Block title bar history button"),
                             icon: "clock.arrow.circlepath", submenu: entries)
    }

    /// Submenu title: merged into one line, middle-truncated when too long (a command has information at both ends: the program name at the head, the file / host at the tail).
    static func title(_ command: String) -> String {
        let line = SessionHistory.singleLine(command)
        guard line.count > historyTitleLength else { return line }
        let half = (historyTitleLength - 1) / 2
        return String(line.prefix(half)) + "…" + String(line.suffix(historyTitleLength - 1 - half))
    }
}
