import CommandBook
import Foundation
import Observation

/// Wires the command book to the views: store, observer, restart offer, launch sheet.
/// It holds no tasks itself (the scan task is in `CommandObserver`, the save task in `CommandBookStore`).
@MainActor
@Observable
public final class CommandBookCoordinator {
    public let store: CommandBookStore
    @ObservationIgnored let session: IMuxSession
    @ObservationIgnored let observer: CommandObserver
    /// The pane process tree the observer produces as a by-product (used to classify sidebar icons, see `PaneProcesses`).
    public var paneProcesses: PaneProcesses { observer.paneProcesses }
    @ObservationIgnored let now: () -> Date
    /// The launch sheet being shown; nil means none.
    public var launchSheet: LaunchSheetModel?
    /// The edit / add sheet being shown; nil means none.
    public var editor: EntryEditorModel?
    /// The ⇧⌘K overlay; nil means it is not open. A new one is created each time it opens, with the query starting empty.
    public var quickLaunch: QuickLaunchModel?
    /// The group edit sheet being shown; nil means none.
    public var projectEditor: ProjectEditorModel?
    /// The Settings page being shown (`SettingsView`); nil means not open. Entries: the settings menu at the bottom of the left column, and the app menu ⌘,.
    /// When it closes, re-check the shell integration's disk state: just installed / just removed, and the hint at the top of the terminal area has to follow.
    @ObservationIgnored private var tmuxUpgrade: TmuxUpgrade?
    public var settings: SettingsModel? {
        didSet { if settings == nil, oldValue != nil { refreshShellIntegrationStatus() } }
    }
    /// Builds the installer (`live()` runs one `zsh -c` to ask for ZDOTDIR, so it is neither called on the main thread nor called early).
    /// nil = do not check disk state and show no hint in the terminal area (the default; tests do not read the developer's dotfiles); only `main.swift` injects `{ .live() }`.
    /// Settings is opened by the user, so it opens fine when nil, using `.live()`.
    @ObservationIgnored let makeShellInstaller: (@Sendable () -> ShellIntegrationInstaller)?
    /// iMux's own in-app update. The default is not to check (tests); only `main.swift` injects the Sparkle one.
    public let updates: AppUpdates
    /// The integration state on disk (the login shell's one); nil = not finished checking, or the shell is unsupported.
    public internal(set) var shellIntegrationStatus: ShellIntegrationInstaller.Status?
    /// The "Set Up / Repair" hint was dismissed. Stored in UserDefaults (`panelDefaults`); dismissing is permanent.
    public internal(set) var shellHintDismissed: Bool
    static let shellHintDismissedKey = "ShellIntegrationHintDismissed"
    /// The fingerprint of the hook version at the time the "Update Hook" hint was dismissed (`ShellIntegrationHint.fingerprint`): the hint comes back when a newer hook appears.
    public internal(set) var shellUpdateHintDismissedFor: String?
    static let shellUpdateHintDismissedKey = "ShellIntegrationUpdateHintDismissed"
    /// The update window (`ShellHookUpdatePrompt`) shown once after launch when the hook is an old version.
    var shellUpdatePrompt: ShellHookUpdatePrompt?
    /// Already shown during this launch: "Later" = ask again next launch, do not bother again this time.
    @ObservationIgnored private var shellUpdatePromptOffered = false
    /// The user clicked "Update Now / Apply Now" once in the popup: afterwards, update and reload silently at launch, with no popup.
    /// Why ask only once: a pane that is always running a program (ssh, a service) never returns to the prompt, and counts as "pending" on every launch,
    /// so the window would pop up every time (owner feedback, 2026-10-16).
    public internal(set) var shellHookAutoApply: Bool
    static let shellHookAutoApplyKey = "ShellHookAutoApply"
    /// Get already-open shells to use the new hook (signal / type for them / wait for idle).
    @ObservationIgnored lazy var shellHookReloader = ShellHookReloader(session: session, processes: paneProcesses)
    /// The startup footprint learned by "Reclaim Memory": directory + command → footprint right after launch (spec 2026-10-16-imux-memory-design §3.6).
    /// Memory only: after iMux restarts it learns again from the next launch it sees first-hand.
    @ObservationIgnored var startupFootprints: [String: UInt64] = [:]
    /// Undoable operations, the most recent last (spec §8.5). internal(set): writes happen in the `+Organize` extension.
    public internal(set) var undoStack: [CommandBookUndo] = []
    /// The Runbook view's own search and list state, independent of the ⇧⌘K overlay (created fresh each time it opens).
    /// The Runbook used to be a tab of the sidebar (key `SidebarTab`) and now takes the main area (spec 2026-10-22-imux-runbook-main-view-design);
    /// the toggle is `IMuxSession.isRunbookOpen`, not persisted. The old key `SidebarTab` and the even older `CommandPanelOpen` are neither read, written nor deleted: so it can be rolled back.
    public let panel: QuickLaunchModel
    /// Which scope the Runbook rests on (spec 2026-10-22-imux-runbook-scopes-design §3.1). Kept here rather than on the view:
    /// the view is rebuilt every time it opens, and closing then reopening should stay on the same scope; not persisted, restarting returns to "Common".
    public var runbookScope: RunbookScope = .frequent
    /// The names of the restorable sessions in the batch the user dismissed the auto-backup banner for; prompt again when the batch changes (§3.4). Runtime state.
    public var dismissedRestoreNames: Set<String>?
    /// nil = preferences are not persisted (the default, test isolation). Only `main.swift` explicitly passes `.standard`.
    @ObservationIgnored let panelDefaults: UserDefaults?
    /// The sidebar width (changed by dragging the divider). Kept here because it is a "sidebar preference",
    /// and this is the only object that `main.swift` injects UserDefaults into.
    public internal(set) var sidebarWidth: CGFloat
    static let sidebarWidthKey = "SidebarWidth"
    /// App appearance (Settings "General"). A change takes effect immediately and is persisted (when `panelDefaults` exists).
    public var appearance: AppAppearance {
        didSet {
            guard appearance != oldValue else { return }
            panelDefaults?.set(appearance.rawValue, forKey: Self.appearanceKey)
            appearance.apply()
        }
    }
    static let appearanceKey = "AppAppearance"
    /// Switch to the English input method when keyboard focus enters the terminal (Settings "General", on by default). Persisting and installing the hook only happen when `panelDefaults` exists:
    /// tests do not inject it, so the developer machine's input method is never touched.
    public var switchesToEnglishInput: Bool {
        didSet {
            guard switchesToEnglishInput != oldValue else { return }
            panelDefaults?.set(switchesToEnglishInput, forKey: Self.switchesToEnglishInputKey)
            installInputSourceHook()
        }
    }
    static let switchesToEnglishInputKey = "TerminalSwitchesToEnglishInput"
    /// Add a light red background to error lines in the terminal (Settings "General", off by default: a false positive would be drawn right on the screen).
    public var highlightsErrorLines: Bool {
        didSet {
            guard highlightsErrorLines != oldValue else { return }
            panelDefaults?.set(highlightsErrorLines, forKey: Self.highlightsErrorLinesKey)
        }
    }
    static let highlightsErrorLinesKey = "TerminalHighlightsErrorLines"

    private func installInputSourceHook() {
        TerminalFocus.onEnterTerminal = panelDefaults != nil && switchesToEnglishInput
            ? { _ in KeyboardInputSource.selectASCIILayout() } : nil
    }
    /// UI language (Settings "General"). Persisted to this app domain's `AppleLanguages` (when `panelDefaults` exists), effective after a restart.
    public var language: AppLanguage {
        didSet {
            guard language != oldValue, let panelDefaults else { return }
            language.store(in: panelDefaults)
        }
    }
    /// The language actually in use for this launch; when it differs from the language `language` resolves to, Settings prompts for a restart.
    @ObservationIgnored let launchLanguage: AppLanguage
    /// The language "Follow System" resolves to. Equals `launchLanguage` when UserDefaults is not injected (tests): the developer machine's system language is not read.
    @ObservationIgnored let systemLanguage: AppLanguage
    /// Entries being launched (the launch request has not returned yet). The panel is always there and the run button is always present, so a double click would trigger twice.
    /// From when the launch returns until the next scan recognizes it (up to 10 seconds), `recentLaunches` keeps blocking
    /// (spec §7.1: a duplicate launch almost always collides on a port).
    public internal(set) var launching: Set<UUID> = []
    /// Entries launched successfully from every entry point (run on a row, the launch panel), see `RecentLaunches`.
    @ObservationIgnored var recentLaunches = RecentLaunches()
    /// Auto restore (`+AutoRestore`): the connection state last seen, whether it is being tracked, and the backup that was already auto-restored.
    @ObservationIgnored var lastConnectionStatus: ConnectionStatus = .idle
    @ObservationIgnored var tracksConnection = false
    @ObservationIgnored var autoRestoredBackupAt: Date?
    /// Problem hints the user dismissed during this run.
    public var problemDismissed = false

    /// Called by `IMuxAppDelegate.applicationWillTerminate`: stop scanning and write to disk synchronously.
    public static var terminationHook: (@MainActor () -> Void)?
    /// The outlet of the menu bar "Commands" menu (`CommandMenu`), the same pattern as `terminationHook`.
    public static var menuHandler: (@MainActor (CommandMenuAction) -> Void)?
    public static var menuAvailability: (@MainActor (CommandMenuAction) -> Bool)?
    /// Whether the menu item gets a checkmark (when the Runbook view is open, "Show Runbook" is checked).
    public static var menuChecked: (@MainActor (CommandMenuAction) -> Bool)?

    public init(session: IMuxSession, store: CommandBookStore,
                probe: any ProcessProbe = LibprocProcessProbe(), now: @escaping () -> Date = Date.init,
                panelDefaults: UserDefaults? = nil,
                makeShellInstaller: (@Sendable () -> ShellIntegrationInstaller)? = nil,
                updates: AppUpdates? = nil) {
        self.session = session
        self.updates = updates ?? .disabled()
        self.makeShellInstaller = makeShellInstaller
        self.store = store
        self.now = now
        self.observer = CommandObserver(probe: probe, store: store, model: session.model, now: now)
        self.panelDefaults = panelDefaults
        let width = panelDefaults?.object(forKey: Self.sidebarWidthKey) as? Double
        self.sidebarWidth = IMuxMetric.clampSidebarWidth(width.map { CGFloat($0) } ?? IMuxMetric.sidebarWidth)
        self.appearance = panelDefaults?.string(forKey: Self.appearanceKey).flatMap(AppAppearance.init(rawValue:))
            ?? .system
        self.switchesToEnglishInput = panelDefaults?.object(forKey: Self.switchesToEnglishInputKey) as? Bool ?? true
        self.highlightsErrorLines = panelDefaults?.bool(forKey: Self.highlightsErrorLinesKey) ?? false
        let language = panelDefaults.map { AppLanguage.stored(in: $0, bundleID: Bundle.main.bundleIdentifier) } ?? .system
        self.language = language
        let launch = AppLanguage.effective(in: L10n.bundle)
        self.launchLanguage = launch
        self.systemLanguage = panelDefaults.map { AppLanguage.systemResolved(in: L10n.bundle, globalDefaults: $0) } ?? launch
        self.panel = QuickLaunchModel(document: { store.document })
        self.shellHintDismissed = panelDefaults?.bool(forKey: Self.shellHintDismissedKey) ?? false
        self.shellUpdateHintDismissedFor = panelDefaults?.string(forKey: Self.shellUpdateHintDismissedKey)
        self.shellHookAutoApply = panelDefaults?.bool(forKey: Self.shellHookAutoApplyKey) ?? false
    }

    public func start() {
        // Apply the saved appearance at launch; when following the system, do not touch NSApp (tests have no panelDefaults, so it is left alone).
        if appearance != .system { appearance.apply() }
        installInputSourceHook()
        observer.start()
        Self.terminationHook = { [weak self] in self?.stop() }
        Self.menuHandler = { [weak self] in self?.handleMenu($0) }
        Self.menuAvailability = { [weak self] in self?.isMenuActionAvailable($0) ?? false }
        Self.menuChecked = { [weak self] in $0 == .showCommands && self?.session.isRunbookOpen == true }
        updates.onFocusRequest = { [weak self] in self?.presentSettings(.about) }
        refreshShellIntegrationStatus()
        startAutoBackup()
        // Reuse an idle same-named window at launch: the foreground is a shell with no process beneath it (when the foreground is a script like `bash run-all.sh`,
        // tmux also reports bash, so looking only at the foreground would misjudge idle) and not inside a full-screen program.
        let processes = paneProcesses
        session.isIdleShell = { [weak processes] pane in
            guard let processes, !pane.alternateOn,
                  let foreground = processes.command(of: pane.paneID, fallback: pane.currentCommand) else { return false }
            return ShellHookReloader.shellNames.contains(ShellHookReloader.normalized(foreground))
                && processes.hasNoDescendants(pane.paneID)
        }
        // A restored screen has no OSC 133 marks: ask an idle zsh to redraw its prompt, so click-to-position the cursor works immediately.
        session.onPaneRestored = { [weak self] pane in
            Task { @MainActor [weak self] in await self?.shellHookReloader.redrawPrompt(pane: pane) }
        }
    }

    public func stop() {
        observer.stop()
        // Record one last time before quitting (spec 2026-10-18 §4), then write to disk synchronously.
        refreshBackup()
        stopAutoBackup()
        session.isIdleShell = nil
        store.flush()
        session.onPaneRestored = nil
        shellHookReloader.stop()
    }

    public var offer: RestartOffer? {
        RestartOffer.make(from: store.document, now: now(), excluding: pendingLaunches)
    }

    /// Entries just launched and not yet recognized by a scan: every "already running" check counts them in.
    var pendingLaunches: Set<UUID> { recentLaunches.pending(in: store.document, now: now()) }

    /// Record the entries that launched successfully. The launch panel calls it once after each batch.
    func noteLaunched(_ outcomes: [UUID: LaunchOutcome]) {
        let launched = outcomes.compactMap { id, outcome -> UUID? in
            if case .launched = outcome { return id }
            return nil
        }
        guard !launched.isEmpty else { return }
        recentLaunches.note(launched, at: now())
    }

    /// When connected, use a banner; with no sessions the entry is on the recovery page, so no duplicate banner (spec §7.3).
    public var showsBanner: Bool {
        if case .noSessions = session.model.status { return false }
        guard let offer else { return false }
        return offer.showsBanner(dismissedAt: store.document.running.offerDismissedAt)
    }

    public var recoveryOffer: RestartOffer? {
        guard isRecovering else { return nil }
        return offer
    }

    /// No sessions, resting on the recovery page (the server is not there after boot, or the server was restarted).
    var isRecovering: Bool {
        if case .noSessions = session.model.status { return true }
        return false
    }

    public var visibleProblem: String? { problemDismissed ? nil : store.problem }

    /// Dismissing the banner does not delete the lost list: with no sessions the recovery page still offers the entry; when connected, the banner
    /// reappears only after the next new loss. "Restart Commands Lost with the Terminal…" in the menu bar "Commands" menu is the permanent entry (`CommandMenu`).
    public func dismissBanner() {
        let at = now()
        store.update { $0.running.offerDismissedAt = at }
    }

    /// Open Settings. If already open, only switch pages (choosing another page from the menu does not close and reopen).
    public func presentSettings(_ page: SettingsPage? = nil) {
        if let settings {
            if let page { settings.page = page }
            return
        }
        guard !isShowingSheet else { return }
        closeQuickLaunch()
        let model = session.model
        let shell = ShellIntegrationModel(
            installer: (makeShellInstaller ?? { .live() })(), detectedShell: ShellIntegrationInstaller.detectLoginShell(),
            hookSeen: { model.snapshot?.panes.contains { $0.lastExit != nil } ?? false })
        let about = SettingsAboutInfo(appVersion: updates.versionText, tmuxPath: session.tmuxInstall?.path,
                                      tmuxVersion: session.tmuxInstall?.version, socketName: session.socketName)
        updates.refresh()
        settings = SettingsModel(page: page ?? .general, shellIntegration: shell, updates: updates,
                                 appearance: appearance, onAppearanceChange: { [weak self] in self?.appearance = $0 },
                                 language: language, launchLanguage: launchLanguage, systemLanguage: systemLanguage,
                                 onLanguageChange: { [weak self] in self?.language = $0 },
                                 switchesToEnglishInput: switchesToEnglishInput,
                                 onSwitchesToEnglishInputChange: { [weak self] in self?.switchesToEnglishInput = $0 },
                                 highlightsErrorLines: highlightsErrorLines,
                                 onHighlightsErrorLinesChange: { [weak self] in self?.highlightsErrorLines = $0 },
                                 // The restart uses `open` to reopen itself without the environment variables: an instance on an isolated socket would connect to the default server after restarting,
                                 // so "Restart Now" is offered only on the default server with UserDefaults injected (the real app, not tests).
                                 onRelaunch: panelDefaults != nil && session.socketName == "default"
                                    ? { AppRelaunch.relaunch() } : nil,
                                 about: about, tmuxUpgrade: tmuxUpgradeModel)
    }

    /// Lives as long as the coordinator: if Settings is closed halfway through an upgrade, the state remains and is visible when reopened.
    private var tmuxUpgradeModel: TmuxUpgrade {
        if let tmuxUpgrade { return tmuxUpgrade }
        let model = TmuxUpgrade(session: session)
        model.onStart = { [weak self] in self?.settings = nil }
        tmuxUpgrade = model
        return model
    }

    public func presentShellIntegration() { presentSettings(.shellIntegration) }

    /// The shell-integration hint at the top of the terminal area (criteria in `ShellIntegrationHint`).
    public var shellHint: ShellIntegrationHint? {
        let shell = ShellIntegrationInstaller.detectLoginShell()
        return ShellIntegrationHint.kind(
            status: shellIntegrationStatus, dismissed: shellHintDismissed,
            dismissedUpdate: shell.map { shellUpdateHintDismissedFor == ShellIntegrationHint.fingerprint($0) } ?? false,
            paneExits: session.model.snapshot.map { $0.panes.map(\.lastExit) })
    }

    public func dismissShellHint() {
        switch shellHint {
        case .update?:
            guard let shell = ShellIntegrationInstaller.detectLoginShell() else { return }
            let fingerprint = ShellIntegrationHint.fingerprint(shell)
            shellUpdateHintDismissedFor = fingerprint
            panelDefaults?.set(fingerprint, forKey: Self.shellUpdateHintDismissedKey)
        default:
            shellHintDismissed = true
            panelDefaults?.set(true, forKey: Self.shellHintDismissedKey)
        }
    }

    /// The primary button in the popup.
    /// - "Update Now" (the hook file is an old version): only overwrite the hook file (the rc already references it, so `install` will not append again),
    ///   then have the open panes reload. On error (permissions, disk), close the popup and open Settings, which has the full state and error description.
    /// - "Apply Now" (the file is already the new version, and open panes still use the old hook): only reload.
    func acceptShellUpdate() {
        guard var prompt = shellUpdatePrompt, makeShellInstaller != nil else { return }
        let installFirst: Bool
        switch prompt.phase {
        case .offer: installFirst = true
        case .applyOffer: installFirst = false
        case .working, .done: return
        }
        shellHookAutoApply = true
        panelDefaults?.set(true, forKey: Self.shellHookAutoApplyKey)
        prompt.phase = .working
        shellUpdatePrompt = prompt
        Task { [weak self] in
            guard let self else { return }
            guard let summary = await self.performShellUpdate(shell: prompt.shell, installFirst: installFirst) else {
                self.shellUpdatePrompt = nil
                self.presentShellIntegration()
                return
            }
            self.shellUpdatePrompt?.phase = .done(summary)
        }
    }

    /// Update the hook file (`installFirst`) and have the open panes reload. nil = the file could not be updated to the current version
    /// (permissions, disk); the caller decides how to tell the user.
    /// `waitForPanes`: at launch the connection may not have a snapshot yet, so wait before reloading (the file is swapped first regardless).
    private func performShellUpdate(shell: ShellIntegrationShell, installFirst: Bool,
                                    waitForPanes: Bool = false) async -> ShellHookReloadSummary? {
        guard let makeShellInstaller else { return nil }
        let (status, hookFile) = await Task.detached { () -> (ShellIntegrationInstaller.Status?, String) in
            let installer = makeShellInstaller()
            if installFirst {
                do { try installer.install(shell) } catch { return (nil, "") }
            }
            return (installer.status(shell), installer.hookPathForShell(shell))
        }.value
        if let status { shellIntegrationStatus = status }
        guard status == .installed(outdated: false) else { return nil }
        var summary = ShellHookReloadSummary()
        if waitForPanes, !(await waitForSnapshot()) { return summary }
        if let plan = await shellHookReloader.plan(shell: shell) {
            summary = shellHookReloader.apply(plan, shell: shell, hookFile: hookFile)
        }
        return summary
    }

    /// "Later": do not ask again for this launch; ask again at the next launch.
    func postponeShellUpdate() { shellUpdatePrompt = nil }

    /// "Skip This Version": record this hook version's fingerprint; ask again when a newer hook appears.
    func skipShellUpdateVersion() {
        guard let prompt = shellUpdatePrompt else { return }
        let fingerprint = ShellIntegrationHint.fingerprint(prompt.shell)
        shellUpdateHintDismissedFor = fingerprint
        panelDefaults?.set(fingerprint, forKey: Self.shellUpdateHintDismissedKey)
        shellUpdatePrompt = nil
    }

    func finishShellUpdate() { shellUpdatePrompt = nil }

    /// Check disk state on a background thread (including one time-bounded `zsh -c`), then write back on the main thread.
    /// Checked even if the "Set Up" hint was dismissed: "Update" has its own dismissal marker. At most one window pops up per launch:
    /// - the hook file is an old version → "Update Now";
    /// - the file is already new but open panes still use the old hook (restarting iMux does not get them to switch) → "Apply Now".
    func refreshShellIntegrationStatus() {
        guard let makeShellInstaller, let shell = ShellIntegrationInstaller.detectLoginShell() else { return }
        Task { [weak self] in
            let (status, hookPath) = await Task.detached { () -> (ShellIntegrationInstaller.Status, String) in
                let installer = makeShellInstaller()
                return (installer.status(shell), installer.displayPath(installer.hookURL(shell)))
            }.value
            guard let self else { return }
            self.shellIntegrationStatus = status
            // Consent was given: finish silently, and open Settings only on error (it has the full error description).
            if self.shellHookAutoApply {
                guard status == .installed(outdated: true) || status == .installed(outdated: false) else { return }
                if await self.performShellUpdate(shell: shell, installFirst: status == .installed(outdated: true),
                                                 waitForPanes: true) == nil {
                    self.presentShellIntegration()
                }
                return
            }
            guard !self.shellUpdatePromptOffered, !self.isShowingSheet else { return }
            if self.shellHint == .update {
                self.shellUpdatePromptOffered = true
                self.shellUpdatePrompt = ShellHookUpdatePrompt(shell: shell, hookPath: hookPath)
                return
            }
            guard status == .installed(outdated: false), await self.waitForSnapshot(),
                  let plan = await self.shellHookReloader.plan(shell: shell) else { return }
            let pending = ShellHookReloadSummary.pending(plan)
            guard pending > 0, !self.shellUpdatePromptOffered, !self.isShowingSheet else { return }
            self.shellUpdatePromptOffered = true
            self.shellUpdatePrompt = ShellHookUpdatePrompt(shell: shell, phase: .applyOffer(panes: pending),
                                                           hookPath: hookPath)
        }
    }

    /// At launch the connection may not have its first snapshot yet: wait up to 10 seconds.
    private func waitForSnapshot() async -> Bool {
        for _ in 0..<100 {
            if session.model.snapshot != nil { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return session.model.snapshot != nil
    }

    public func presentLaunchSheet() {
        guard let offer else { return }
        launchSheet = LaunchSheetModel(offer: offer, existingSessions: Set(session.model.sessions.map(\.name)),
                                       onIgnore: { [weak self] in self?.forgetLost($0) },
                                       onLaunched: { [weak self] in self?.noteLaunched($0) })
    }

    /// "Ignore" one entry in the launch panel: remove it from the lost list so it no longer appears in the restart offer (the entry itself stays in the command book).
    /// Losing it again (stopping with the terminal next time) records it again.
    func forgetLost(_ entryID: UUID) {
        store.update { $0.running.lost.removeAll { $0.entryID == entryID } }
    }
}
