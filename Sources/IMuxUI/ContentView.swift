import AppKit
import SwiftUI
import TmuxCore

// MARK: - Size note (this repo's criterion: code lines > 400 need one sentence of reason)
//
// This file measurably crosses the line (mechanical scan:
// `grep -vcE '^[[:space:]]*(//|///|\*|$)'`, scanning the whole repo together, naming no suspects). Reason:
//
// It is not "a pile of unrelated things stacked together". `ContentView` is this app's only root view,
// and each section either directly consumes the observation of `session` / `model`, or holds an
// AppKit lifecycle that only the root view can hold (`portPresence`, `autosizer`, `paneShortcutMonitor`).
//
// **If it really must be split, split by "surfaces on screen", not by "kind of code".** The ready-made boundary:
// pane splitting: `terminal` / `pane` / `dividerHandle` / `dividerDrag`
// → `PaneSplitView`.
//
// **Why not split now**: the split gesture's `@State` (`dividerDrag`)
// just landed and has not passed manual acceptance. Splitting it out would both move
// state ownership and change behavior in one change — when something really breaks, you could not tell which half did it. Split after the split gesture is accepted.
//
// **The "way of satisfying it" not accepted**: moving the methods verbatim into a `ContentView+Xxx.swift` extension. That only
// spreads the line count across two files with responsibilities unchanged — by the repo's rules that is gaming the metric, not satisfying it.

public struct ContentView: View {
    // Deliberately a plain let rather than @Bindable: @Observable's body-level tracking does not depend on a property
    // wrapper — as long as body (or a computed property it calls, such as blockArea) directly reads a
    // property of session, SwiftUI re-evaluates body when that property changes, and @Bindable
    // does not make that any "smarter". The point of @Bindable is to produce two-way bindings like `$session.xxx`;
    // this view never needs to write back to session itself.
    // (SessionSidebar likewise: a plain let, producing no `$model.xxx` binding. Sidebar clicks go through
    // `SessionMenuActions.open` → `IMuxSession.reveal(sessionID:)`.)
    let session: IMuxSession
    private var model: AppModel { session.model }

    public init(session: IMuxSession) {
        self.session = session
    }

    /// The sole local monitor for pane-level and navigation shortcuts (⌘D / ⌘W / ⌘T / ⌘1–9 / ⌃Tab …).
    /// A key can be claimed by only one monitor: when two monitors claim the same key, who sees it first depends on install order,
    /// and whichever returns nil first swallows the event.
    @State private var paneShortcutMonitor: Any?

    /// The divider segment being dragged and the number of cells it has crossed. **Drives only the preview** — during the drag not a single
    /// command is sent (see `dividerHandle` for the §58.3 trade-off).
    private struct DividerDrag: Equatable {
        let id: String
        var cells: Int
    }
    @State private var dividerDrag: DividerDrag?

    /// The port panel's "presence side effects" (polling on/off, pause when covered).
    ///
    /// The panel itself is now the main area's port view (`PortsView`, an ordinary SwiftUI view) and no longer has its own `NSWindow`;
    /// this object handles only the parts **a view cannot draw**. It still follows this file's existing practice —
    /// AppKit lifecycles are built and torn down in the view layer, not in `IMuxSession` (which does not need tmux).
    @State private var portPresence: PortPanelPresence?
    @State private var autosizer: WindowAutosizer?

    /// Overlay coordination (kill confirmation, rename). **A separate object**: `ContentView` is already
    /// coordinating the main area's lifecycle, and stuffing the overlays' lifecycle in too would make one type hold two unrelated
    /// threads — defects cluster exactly at that kind of interweaving.
    @State private var overlays = OverlayCoordinator()
    /// The command book (⇧⌘K overlay, Runbook). Injected by `main.swift`; tests may not have it.
    @Environment(CommandBookCoordinator.self) private var commandBook: CommandBookCoordinator?
    /// The file browser. `nil` = never opened; opening and then closing only hides it (`isOpen`),
    /// so on reopening it is still where the user last browsed, rather than jumping back to cwd each time.
    @State private var files: FileBrowserModel?
    @State private var filesOpen = false
    /// The path bar's line count: the focused pane's `history_size` (spec 2026-10-16-imux-memory-design §3.3).
    /// It remembers which pane it belongs to; after the focus changes and before a new value arrives, the old number is not passed off.
    @State private var historyLines: (pane: String, lines: Int)?
    /// The "Reclaim Memory" awaiting second confirmation (spec 2026-10-16-imux-memory-design §3.6).
    @State private var reclaimTarget: ReclaimPlan?
    /// Whether the sidebar is expanded. Runtime state, not persisted: collapsing only temporarily makes room for the terminal.
    /// The one-click install on the tmux-unavailable page (`TmuxInstallPanel`). Kept here rather than in the recovery page: re-detecting rebuilds the recovery page, and the install state must not be lost with it.
    @State private var tmuxInstaller = TmuxInstallRunner()
    @State private var sidebarOpen = true
    /// The sidebar width. Only this changes during a drag; it is handed to `CommandBookCoordinator` to persist (if present) only on release.
    @State private var sidebarWidth = IMuxMetric.sidebarWidth
    /// The width when this drag started; nil = not dragging.
    @State private var sidebarDragStart: CGFloat?

    struct SessionRef: Identifiable, Equatable { let id: String }


    public var body: some View {
        // Every column runs from the window top to the window bottom (same as the Claude desktop app): no full-width title bar,
        // and no bottom status bar. The toolbar (the traffic-light row) belongs to the sidebar column.
        HStack(spacing: 0) {
            if sidebarOpen {
                VStack(spacing: 0) {
                    toolbar
                    SidebarView(model: model, activity: session.activity, health: session.health,
                                actions: overlays.sessionMenuActions(session, scripts: scriptEnvironment,
                                                                     focusedPane: { focusedPaneInfo }),
                                ports: session.ports,
                                isRunbookOpen: session.isRunbookOpen)
                }
                // **The sidebar must have a fixed width.** The toolbar has a `Spacer`, and without a fixed width it would stretch this column
                // and squeeze the terminal area out (measured in the previous version: the sidebar took most of the window).
                .frame(width: sidebarWidth)
                .background(IMuxColor.bgSide)
                IMuxSeparator(.vertical)
                    .overlay { sidebarResizeHandle }
            }
            VStack(spacing: 0) {
                // When the sidebar is collapsed, the toolbar moves above the terminal area: the traffic lights need somewhere to go, and the expand button has to be there too.
                if !sidebarOpen {
                    toolbar
                        .background(IMuxColor.bgSide)
                        .overlay(alignment: .bottom) { IMuxSeparator(.horizontal) }
                }
                // The banner hangs below the block's title bar (`TerminalBlockView.banner`), with the title bar flush with the window top.
                // The port view and the Runbook view replace the terminal area (spec 2026-10-16-imux-port-view-design §3.2,
                // 2026-10-22-imux-runbook-main-view-design): the terminal stays in the view tree,
                // merely invisible and unclickable — the SwiftTerm renderer and the episode are unaffected, and switching back needs no rebuild.
                ZStack {
                    blockArea
                        .opacity(session.isTerminalHidden ? 0 : 1)
                        .allowsHitTesting(!session.isTerminalHidden)
                        .accessibilityHidden(session.isTerminalHidden)
                    if session.ports.isPanelOpen {
                        PortsView(model: session.ports)
                    } else if session.isRunbookOpen, let commandBook {
                        RunbookView(coordinator: commandBook, model: commandBook.panel)
                    }
                }
            }
            .frame(minWidth: IMuxMetric.terminalMinWidth, maxWidth: .infinity,
                   minHeight: IMuxMetric.terminalMinHeight, maxHeight: .infinity)
            .overlay(alignment: .bottomTrailing) {
                StatusPillView(status: model.status,
                               isLetterboxed: session.paneGroup.isLetterboxed,
                               notice: model.notice)
                    .animation(IMuxMetric.hover, value: model.notice)
            }
        }
        .frame(maxHeight: .infinity)
        .background(IMuxColor.bgChrome)
        // **Must yield the top safe area.** The window has `fullSizeContentView`, so content should
        // start from y=0; but `NSHostingView` still reserves a strip of about 30pt for the title bar by default,
        // so our self-drawn 40pt title bar is pushed down as a whole — measured (screenshot, color sampled row by row) the divider
        // lands at y=71 rather than y=40, and the title row is thus lower than the system traffic lights by a whole band.
        //
        // It went unnoticed for so long because `applyChrome` sets the window background to almost the same color as
        // `--bg-chrome`: the strip that was yielded blends with the title bar and looks like
        // "the title bar is a bit tall", rather than "the content was pushed down".
        .ignoresSafeArea(.container, edges: .top)
        .modifier(IMuxOverlays(session: session, overlays: overlays))
        .modifier(CommandBookSheets())
        // When tmux is unavailable, the user has most likely gone to a terminal to install tmux / Homebrew: coming back to iMux re-detects automatically, with no button to click.
        // Done only in these two states (a normal disconnect does not auto-reconnect, reason in `recoveryArea`); not interrupted while iMux itself is running brew.
        // Likewise with no sessions: the user has most likely gone to a terminal to run `tmux new`, and on return it connects, so this page does not offer "Reconnect".
        // Not touched while the launch panel is open: the user is restoring, and reconnecting would interrupt it.
        // Finder "Open in iMux": create on arrival; if not connected, queue it and look again when the state changes (on a cold start the URL arrives before the connection).
        .onChange(of: FolderOpenRequests.shared.paths, initial: true) { _, _ in drainFolderRequests() }
        .onChange(of: model.status) { _, _ in drainFolderRequests() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            switch model.status {
            case .tmuxUnavailable:
                guard !tmuxInstaller.isRunning else { return }
            case .noSessions:
                guard commandBook?.launchSheet == nil else { return }
            default:
                return
            }
            Task { await session.reconnect() }
        }
        .background(HostWindowReader { window in
            portPresence?.attach(to: window)
            autosizer?.attach(to: window)
        })
        .onAppear {
            installPaneShortcutMonitor()
            if let saved = commandBook?.sidebarWidth { sidebarWidth = saved }
            // Wired alongside the local monitor: managing AppKit lifecycles in the view layer is this file's
            // existing practice. This part does not need tmux, so it does not go into IMuxSession.
            portPresence = PortPanelPresence(model: session.ports)
            autosizer = WindowAutosizer()
        }
        .onDisappear {
            removePaneShortcutMonitor()
            // **Must tear down**: just setting the reference to nil does not stop a polling Task that is already running,
            // which would orphan and idle, one lsof + ps round every 4 seconds. Reason in `PortPanelPresence`.
            portPresence?.teardown()
            portPresence = nil
            autosizer = nil
        }
    }

    /// A command from the file panel menu: sent and Entered only when the focused pane is an idle shell. When the foreground is running another program
    /// (vim, ssh, Claude Code), not a single character is sent — typing `ls …⏎` into vim edits someone else's file.
    /// After sending, collapse the panel and give the keyboard back to the terminal: the panel covers 2/3 of the terminal, and without collapsing the output cannot be seen.
    /// Returns nil = executed; otherwise the reason it was not sent, shown at the bottom of the panel.
    private func runFromFiles(_ command: String) -> String? {
        guard let pane = focusedPaneInfo else { return L10n.tr("No pane has focus. Click the terminal you want to use first.", comment: "File browser run error") }
        guard ProcessCategory.classify(command: pane.currentCommand, descendants: []) == .idleShell else {
            return L10n.tr("\(pane.currentCommand) is running in the foreground, so nothing was sent", comment: "File browser run error")
        }
        // The menu gives a full command: first clear the half-typed text already on the command line and then execute (owner decision, 2026-10-26: it used to append, producing garbled commands).
        session.insertCommand(command, pane: pane.paneID, run: true)
        closeFilesAndFocusTerminal()
        return nil
    }

    /// After a command is sent from the file panel: collapse the panel so the output is visible, and give the keyboard back to the terminal.
    private func closeFilesAndFocusTerminal() {
        filesOpen = false
        if let terminal = TerminalFocus.terminal(in: NSApp.keyWindow) { _ = TerminalFocus.claim(terminal) }
    }

    /// The "package.json" submenu judges whether the pane is busy and how to stop it (`ScriptRunPolicy`): it uses the command book's process table,
    /// the same criterion as `stopPane` uses to judge "back to an idle shell"; with no command book it recognizes only the foreground command tmux reports.
    private var scriptEnvironment: ScriptRunEnvironment {
        guard let book = commandBook else { return .tmuxOnly }
        return ScriptRunEnvironment(
            foreground: { pane in
                let command = book.paneProcesses.command(of: pane.paneID, fallback: pane.currentCommand) ?? pane.currentCommand
                return (command, ProcessCategory.classify(command: command, descendants: book.paneProcesses.names(of: pane.paneID)))
            },
            stop: { await book.stopPane($0) })
    }

    /// Queued "Open in iMux" requests (spec 2026-10-26-imux-finder-open-design §3): when connected, create one session per directory
    /// (the same path as the sidebar's "New Session in Folder"); with no session, the first one brings up a session and the rest wait until connected; in other states they queue.
    private func drainFolderRequests() {
        let requests = FolderOpenRequests.shared
        guard !requests.paths.isEmpty else { return }
        switch model.status {
        case .connected:
            let newSession = overlays.sessionMenuActions(session).newSession
            for path in requests.takeAll() { newSession(path) }
        case .noSessions:
            guard let first = requests.takeFirst() else { return }
            Task { await session.createFirstSession(cwd: first) }
        default:
            return
        }
    }

    /// The toggle on the left of the path bar: when open and already at this path, close it; otherwise open (or relocate).
    private func toggleFiles() {
        let path = focusedPaneInfo?.currentPath ?? NSHomeDirectory()
        if filesOpen, files?.path == path { filesOpen = false } else { openFiles() }
    }

    /// Open the file browser and locate it at the focused block's cwd.
    ///
    /// When already open, **relocate** — what the user clicked is this block's path, meaning "take me here",
    /// not "do nothing if the panel is open".
    private func openFiles() {
        let path = focusedPaneInfo?.currentPath ?? NSHomeDirectory()
        if let files {
            files.go(to: path)
        } else {
            files = FileBrowserModel(path: path, defaults: commandBook?.panelDefaults)
        }
        filesOpen = true
    }

    /// The traffic-light row: collapse the sidebar, the port list (⇧⌘P), the Runbook (⇧⌘R). The latter two share one toggle with their shortcuts.
    private var toolbar: some View {
        TitleBarView(isSidebarOpen: sidebarOpen,
                     onToggleSidebar: { sidebarOpen.toggle() },
                     ports: session.ports,
                     onTogglePorts: { session.togglePorts() },
                     runbook: commandBook.map { RunbookRowState(isOpen: session.isRunbookOpen, document: $0.store.document) },
                     onToggleRunbook: { session.toggleRunbook() })
    }

    /// The drag handle on the sidebar's right edge: an 8pt-wide transparent hit area laid over the 1pt divider. Dragging changes the width in real time
    /// (the terminal area follows, the same path as dragging the window edge), clamped within `sidebarWidthRange`; it is written to disk only on release.
    private var sidebarResizeHandle: some View {
        Color.clear
            .frame(width: 8)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside {
                    NSCursor.resizeLeftRight.set()
                } else if sidebarDragStart == nil {
                    // During a drag the mouse inevitably leaves the handle, and then the cursor **must not** switch back to an arrow (same as the pane divider).
                    NSCursor.arrow.set()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = sidebarDragStart ?? sidebarWidth
                        sidebarDragStart = start
                        sidebarWidth = IMuxMetric.clampSidebarWidth(start + value.translation.width)
                    }
                    .onEnded { _ in
                        sidebarDragStart = nil
                        NSCursor.arrow.set()
                        commandBook?.setSidebarWidth(sidebarWidth)
                    })
    }

    // MARK: - Terminal block

    /// The focused pane's snapshot info. What the cwd bar and the right side of the tmux status bar both show.
    private var focusedPaneInfo: TmuxPaneInfo? {
        if let focused = session.paneGroup.focusedPaneID,
           let pane = model.snapshot?.pane(focused) {
            return pane
        }
        return model.selectedWindowID.flatMap { model.activePane(inWindow: $0) }
    }

    /// The terminal area. When the connection drops it **yields to the recovery panel**.
    ///
    /// The way out must land here, not only on the status bar: after the connection dies the terminal is blank, the title bar
    /// is empty, the sidebar is empty, and the whole UI looks dead; the small line of text on the status bar is at such a time
    /// the corner most easily overlooked (the user's own words were "it's stuck"). Take the biggest spot,
    /// and put "what happened + what to do" dead center.
    @ViewBuilder
    private var blockArea: some View {
        Group {
            if let prompt = RecoveryPrompt(status: model.status) {
                recoveryArea(prompt)
            } else if let windowID = model.selectedWindowID, let window = windowInfo(windowID) {
                windowBlock(window)
            } else {
                // No block at all: connected but the snapshot has no window yet (a very brief intermediate state).
                // Give the focus group an empty grid, not blank — blank looks the same as "broken".
                terminal(session.paneGroup)
            }
        }
        .background(IMuxColor.bgTerm)
    }

    /// Three banners: port conflict, restart lost commands, "arrow keys become ^[[A".
    @ViewBuilder
    private var banners: some View {
        if let signal = session.ports.banner {
            PortConflictBanner(
                signal: signal,
                location: PaneLocation.describe(pane: signal.paneID, in: model.snapshot),
                onOpen: { session.openPorts(port: signal.port) },
                onDismiss: { session.ports.dismissBanner() })
        }
        CommandBookBannerSlot()
        RawEchoBannerSlot(session: session)
    }

    private func windowInfo(_ windowID: String) -> TmuxWindowInfo? {
        model.snapshot?.windows.first { $0.windowID == windowID }
    }

    /// The main area's only block: the current window of the selected session (spec 2026-10-15 §1).
    private func windowBlock(_ window: TmuxWindowInfo) -> some View {
        let group = session.paneGroups[window.windowID]
        let sessionPath = model.sessions.first { $0.sessionID == window.sessionID }?.path
        let pane = focusedPane(inWindow: window.windowID, group: group)
        let lineCount = pane.flatMap { pane in
            historyLines.flatMap { $0.pane == pane.paneID ? $0.lines + pane.height : nil }
        }
        return TerminalBlockView(
            sessionName: model.sessions.first { $0.sessionID == window.sessionID }?.name ?? "—",
            window: window,
            focusedPane: focusedPane(inWindow: window.windowID, group: group),
            isFocused: true,
            onRename: { name in Task { await session.renameSession(window.sessionID, to: name) } },
            category: focusedPane(inWindow: window.windowID, group: group).map { pane in
                ProcessCategory.classify(command: commandBook?.paneProcesses.command(
                                            of: pane.paneID, fallback: pane.currentCommand) ?? pane.currentCommand,
                                         descendants: commandBook?.paneProcesses.names(of: pane.paneID) ?? [])
            },
            onOpenFiles: { toggleFiles() },
            isFilesOpen: filesOpen,
            filesPanel: filesOpen ? files.map { files in
                { height in
                    var panel = FileBrowserView(
                        model: files, availableHeight: height, sessionPath: sessionPath,
                        terminalCwd: focusedPaneInfo?.currentPath,
                        onClose: { filesOpen = false },
                        onRun: { runFromFiles($0) })
                    // Not in the public init: the menu item type is module-internal.
                    panel.packageScripts = { directory in
                        overlays.packageScriptsItem(directory: directory, pane: focusedPaneInfo, session: session,
                                                    environment: scriptEnvironment) { closeFilesAndFocusTerminal() }
                    }
                    return AnyView(panel)
                }
            } : nil,
            onCloseFiles: { filesOpen = false },
            sessionPath: sessionPath,
            history: pane.flatMap { historyContext(sessionID: window.sessionID, pane: $0) },
            search: group.flatMap { g in g.focusedPaneID.flatMap { g.controller(for: $0)?.search } },
            onUnzoom: group?.zoomedPaneID == nil ? nil : { session.toggleZoom(in: group) },
            // × = kill this session, the same confirmation as the left column's right-click; split panes are closed only with ⌘W.
            onClose: { overlays.sessionMenuActions(session).kill(window.sessionID) },
            onAdoptDirectory: { path in Task { await session.adoptDirectory(path, for: window.sessionID) } },
            lineCount: lineCount,
            memory: commandBook?.paneProcesses.sessionMemory(paneIDs: model.paneIDs(in: window.sessionID)),
            memoryMenu: commandBook.map { book in { memoryMenu(book, sessionID: window.sessionID) } },
            banner: AnyView(banners),
            content: {
                if let group {
                    // Margins around the content area (following the Claude desktop app's terminal). Kept **outside** the pane group container:
                    // the group reports cell counts to tmux by the size it is given, so the margins do not fight the cell grid.
                    terminal(group)
                        .padding(EdgeInsets(top: Self.terminalTopMargin, leading: Self.terminalLeadingMargin,
                                            bottom: 8, trailing: Self.terminalTrailingMargin))
                } else {
                    // The group is not built yet (the episode is starting).
                    Self.terminalBackground
                }
            })
            .background(GeometryReader { geometry in
                Color.clear.onChange(of: geometry.size, initial: true) { _, size in
                    autosizer?.consider(columns: 1, rows: 1, blockArea: size)
                }
            })
            // The file panel belongs to "this path of this block": switching session / window collapses it.
            .onChange(of: window.windowID) { _, _ in filesOpen = false }
            // The line count asks only the focused pane of the block on screen; start over when the pane changes, and stop when the view disappears.
            .task(id: pane?.paneID) { await pollLineCount(pane?.paneID) }
            .sheet(item: $reclaimTarget) { plan in
                ReclaimSheet(plan: plan, onCancel: { reclaimTarget = nil }, onConfirm: {
                    reclaimTarget = nil
                    Task { await commandBook?.reclaim(plan) }
                })
            }
            .animation(.easeOut(duration: 0.15), value: filesOpen)
    }

    /// The title bar history dropdown (spec 2026-10-24-imux-per-session-history-design §4): each time it opens, read this session's history file;
    /// when the focused pane is idle at a shell prompt, fill the command line, otherwise only copy (filling in would land in the foreground program).
    private func historyContext(sessionID: String, pane: TmuxPaneInfo) -> SessionHistoryContext? {
        guard let name = model.sessions.first(where: { $0.sessionID == sessionID })?.name else { return nil }
        let socket = session.socketName
        return SessionHistoryContext(
            sessionName: name,
            load: { SessionHistory.load(root: SessionHistory.root(), socket: socket, session: name) },
            busyCommand: busyCommand(pane),
            insert: { [session] command, run in session.insertCommand(command, pane: pane.paneID, run: run) },
            openSettings: commandBook.map { book in { book.presentShellIntegration() } })
    }

    /// The program running in the pane's foreground; nil = idle at the shell prompt, so a command can be filled into the command line.
    private func busyCommand(_ pane: TmuxPaneInfo) -> String? {
        let idle = session.isIdleShell?(pane) ?? SessionHistory.shells.contains(pane.currentCommand)
        return idle ? nil : commandBook?.paneProcesses.command(of: pane.paneID, fallback: pane.currentCommand) ?? pane.currentCommand
    }

    /// The terminal area's right-click menu (`TerminalMenu`). Computed only at the moment it pops up: directory, foreground program and history are all taken from then.
    private func terminalMenu(paneID: String, pointer: TerminalMenu.Pointer) -> [BlockMenuItem] {
        let browsers = pointer.link.map { Browsers.installed(for: $0) } ?? []
        guard let pane = model.snapshot?.pane(paneID) else {
            return TerminalMenu.items(.init(copySelection: pointer.copySelection, paste: pointer.paste,
                                            link: pointer.link, browsers: browsers, run: { _ in }, insert: { _ in }))
        }
        let history = historyContext(sessionID: pane.sessionID, pane: pane)
        let cwd = pane.currentPath.isEmpty ? nil : pane.currentPath
        return TerminalMenu.items(.init(
            cwd: cwd,
            sessionPath: model.sessions.first { $0.sessionID == pane.sessionID }?.path,
            busyCommand: busyCommand(pane),
            packageScripts: cwd.flatMap {
                overlays.packageScriptsItem(directory: $0, pane: pane, session: session, environment: scriptEnvironment)
            },
            stop: overlays.stopItem(pane: pane, session: session, environment: scriptEnvironment),
            history: history?.load(),
            copySelection: pointer.copySelection,
            paste: pointer.paste,
            link: pointer.link,
            browsers: browsers,
            run: { [session] command in session.insertCommand(command, pane: paneID, run: true) },
            insert: { [session] command in session.insertCommand(command, pane: paneID, run: false) }))
    }

    /// The path bar's memory-button menu: at the top an unclickable breakdown, below one item per pane that can be restarted safely (spec §3.6).
    private func memoryMenu(_ book: CommandBookCoordinator, sessionID: String) -> [BlockMenuItem] {
        func info(_ title: String) -> BlockMenuItem { BlockMenuItem(title: title, enabled: false, action: {}) }
        var items: [BlockMenuItem] = []
        if let memory = book.paneProcesses.sessionMemory(paneIDs: model.paneIDs(in: sessionID)) {
            items.append(info(L10n.tr("This session uses \(SessionMemory.format(memory.total))", comment: "Memory menu header")))
            items += memory.top.map { info("\($0.name)  \(SessionMemory.format($0.bytes))") }
            items.append(.separator)
        }
        let plans = book.reclaimPlans(sessionID: sessionID)
        if plans.isEmpty {
            items.append(info(L10n.tr("No programs can be restarted safely", comment: "Memory menu, empty")))
        } else {
            items += plans.map { plan in BlockMenuItem(title: plan.menuTitle) { reclaimTarget = plan } }
        }
        return items
    }

    /// Ask the focused pane's `history_size` every 2 seconds. It is not in the pane snapshot's format: adding it would change the parser format,
    /// and the parser fixture must be captured for real (needs a TTY), a disproportionate cost (spec §3.3).
    private func pollLineCount(_ pane: String?) async {
        guard let pane else { return }
        while !Task.isCancelled {
            if let response = await session.runDirect(PaneLineCount.command(pane: pane)), !response.isError,
               let lines = PaneLineCount.parse(response.lines), !Task.isCancelled {
                if historyLines?.pane != pane || historyLines?.lines != lines { historyLines = (pane, lines) }
            }
            try? await Task.sleep(for: PaneLineCount.interval)
        }
    }

    /// The pane this window shows on the cwd bar and the status bar: its own focused pane first,
    /// falling back to the window's active pane.
    private func focusedPane(inWindow windowID: String,
                             group: PaneGroupController?) -> TmuxPaneInfo? {
        if let paneID = group?.focusedPaneID, let pane = model.snapshot?.pane(paneID) {
            return pane
        }
        return model.activePane(inWindow: windowID)
    }

    // MARK: - pane shortcuts

    private func installPaneShortcutMonitor() {
        guard paneShortcutMonitor == nil else { return }
        paneShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handlePaneShortcut(event) ? nil : event
        }
    }

    private func removePaneShortcutMonitor() {
        if let paneShortcutMonitor { NSEvent.removeMonitor(paneShortcutMonitor) }
        paneShortcutMonitor = nil
    }

    /// - Returns: whether it was handled (when true the monitor swallows this keypress and does not pass it on).
    private func handlePaneShortcut(_ event: NSEvent) -> Bool {
        let window = NSApp.keyWindow
        // Original intent: do not hijack while renaming — Cmd+D would split the screen while the user is halfway through typing.
        // Current state: the inline rename of the sidebar session title (`SessionSidebar`) calls `beginRenaming`,
        // which triggers this guard; the session rename alert (`OverlayCoordinator`) is not wired,
        // and if it should block shortcuts, just call `beginRenaming` as well when it appears.
        guard !TerminalFocus.isRenaming(window) else { return false }
        // While the file panel is open, Esc belongs to the panel (closes it) and is not sent to the terminal. Key code 53 = Esc.
        // With text in the search field, the first Esc clears the search first.
        if filesOpen, event.keyCode == 53,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            if let files, !files.query.isEmpty { files.query = "" } else { filesOpen = false }
            return true
        }
        // While the file panel is open, ⇧⌘. = show / hide hidden files (same as Finder). Recognized by key code (47 = `.`): with ⇧ held the character is `>`.
        if filesOpen, let files, event.keyCode == 47,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift] {
            files.showsHidden.toggle()
            return true
        }
        guard let shortcut = PaneShortcut.parse(
            modifiers: event.modifierFlags,
            characters: event.charactersIgnoringModifiers,
            keyCode: event.keyCode) else { return false }

        // Manually checking a port does not need a focused pane — the use case includes "there is nothing to focus right now,
        // I just want to check a port", so it is placed before the `focused` guard below and not blocked by it.
        // ⇧⌘P is the same toggle as the sidebar "Ports" row (spec 2026-10-16-imux-port-view-design §3.1).
        if case .inspectPort = shortcut {
            if session.ports.isPanelOpen { session.ports.closePanel() } else { session.openPorts(port: nil) }
            return true
        }
        // ⇧⌘R is the same toggle as the sidebar "Runbook" row and the menu "Show Runbook". Not claimed when there is no command book (tests).
        if case .toggleRunbook = shortcut, commandBook != nil {
            session.toggleRunbook()
            return true
        }
        if case .quickLaunch = shortcut {
            commandBook?.toggleQuickLaunch()
            return true
        }
        // The next few do not need a focused pane and are placed before the `focused` guard (a key can have only one monitor
        // claims it, see the comment on `paneShortcutMonitor`).
        // While the port / Runbook view is open: ⌘W returns to the terminal; switching session / window and creating a session return to the terminal first and then switch.
        if session.isTerminalHidden {
            switch shortcut {
            case .closeFocused:
                session.showTerminal()
                return true
            case .newSession, .selectSession, .cycleSession, .cycleWindow:
                session.showTerminal()
            case .split, .toggleZoom, .moveFocus:
                return false   // The terminal is invisible: no splitting / zooming / moving focus
            default:
                break
            }
        }
        if case .closeFocused = shortcut {
            // With no window, let it through: in the zero-session empty state ⌘W should fall to the system (close the window).
            guard model.selectedWindowID != nil else { return false }
            // With only one pane there is no split to close: swallow it and beep, rather than falling to the system (which would close the whole app window).
            if (session.paneGroup.paneIDs.count) < 2 { NSSound.beep(); return true }
            requestCloseFocused()
            return true
        }
        if case .newSession = shortcut {
            overlays.sessionMenuActions(session).newSession(nil)
            return true
        }
        // Not among the above "when the terminal is invisible, return to the terminal first": if the panel was cancelled, leave everything as it was; once chosen, `newSession` switches by itself.
        if case .newSessionInFolder = shortcut {
            overlays.sessionMenuActions(session).newSessionInFolder()
            return true
        }
        // When the terminal is invisible (ports / Runbook), let it through: those two pages have their own filter fields.
        if case .findInTerminal = shortcut {
            guard !session.isTerminalHidden, let focused = session.paneGroup.focusedPaneID,
                  let controller = session.paneGroup.controller(for: focused) else { return false }
            controller.search.focusRequest += 1
            return true
        }
        if case .selectSession(let position) = shortcut {
            if let sid = model.sessionID(atSidebarPosition: position) { session.reveal(sessionID: sid) }
            return true
        }
        if case .cycleSession(let delta) = shortcut {
            if let sid = model.adjacentSessionID(delta) { session.reveal(sessionID: sid) }
            return true
        }
        if case .cycleWindow(let delta) = shortcut {
            if let wid = model.adjacentWindowID(delta) {
                Task { await session.show(windowID: wid) }
            }
            return true
        }
        guard let focused = session.paneGroup.focusedPaneID else { return false }

        switch shortcut {
        case .split(let direction):
            Task { await session.splitPane(focused, direction) }
        case .toggleZoom:
            session.toggleZoom()
        case .moveFocus(let direction):
            // At the edge do nothing, but **still swallow it**: this key combination is ours,
            // and letting it through would make it land in the terminal as an escape sequence nobody wants.
            if let next = session.paneGroup.moveFocus(direction) {
                // When zoomed the neighbors are hidden: have tmux restore first, otherwise focus lands on an invisible pane.
                session.leaveZoom(focusing: next)
                TerminalFocus.focus(paneID: next, in: window)
            }
        case .toggleRunbook:
            return false   // With no command book (tests), do not claim it; let the terminal have it
        case .inspectPort, .quickLaunch, .closeFocused, .newSession, .newSessionInFolder, .findInTerminal,
             .selectSession, .cycleSession, .cycleWindow:
            break  // Already handled above with an early return and cannot reach here; kept only to preserve the exhaustiveness check
        }
        return true
    }

    /// Cmd+W closes the split pane that has focus; with only one pane left, close nothing (`CloseTarget`).
    private func requestCloseFocused() {
        requestCloseFocused(in: session.paneGroup, windowID: model.selectedWindowID)
    }

    /// The same decision, acting on the specified block (gear menu). Does nothing when the group is not built yet.
    private func requestCloseFocused(in group: PaneGroupController?, windowID: String?) {
        guard let group else { return }
        let target = CloseTarget.forCloseFocused(
            paneCount: group.paneIDs.count,
            focusedPaneID: group.focusedPaneID,
            windowID: windowID)
        switch target {
        case nil:
            return
        case .pane(let paneID):
            perform(WindowCloseFlow.begin(paneCloseDecision(for: paneID)),
                    title: L10n.tr("End this pane?", comment: "Close pane alert title"),
                    reevaluate: { paneCloseDecision(for: paneID) },
                    close: { Task { await session.closePane(paneID) } })
        }
    }

    /// The pane close decision. Its criterion shares the same `WindowCloseGuard` as the window's —
    /// there is no reason for the definition of danger (the foreground is not a shell) to change just because it is a pane being closed.
    /// `isLastWindow: false`: this is called only when **there are other panes**,
    /// and closing it makes no window disappear, so the "last window" confirmation layer does not apply.
    private func paneCloseDecision(for paneID: String) -> CloseDecision? {
        guard model.selectedSessionID != nil else { return nil }
        let command = model.snapshot?.pane(paneID)?.currentCommand
            ?? L10n.tr("foreground process", comment: "Fallback name of the running program")
        return WindowCloseGuard.decision(activeCommand: command, isLastWindow: false)
    }

    /// Perform the next step computed by the decision chain. All the judgment is in `WindowCloseFlow` (pure logic, covered
    /// by tests); only two things the UI does remain here: "show a dialog" and "send a command".
    ///
    /// `.ask` uses a sheet (`beginSheetModal`) rather than `runModal()`; this is not a style
    /// preference but a way around a measured macOS 26 fault: Tahoe's alert buttons are rendered by embedded
    /// SwiftUI (`_NSCoreHostingView<AppKitButton>`), and during `runModal()`'s
    /// **nested modal run loop**, once the main window's NSHostingView triggers a
    /// SwiftUI update because of %output, the default button's accent fill layer is torn out entirely — the Phase 2 acceptance sheet 4/11
    /// item "close button invisible for 10+ seconds" was this. A layer-sampling instrument reproduced it in the real app:
    /// with a busy tab printing a date line every 2s, the accent layer was torn out on the first tick after the dialog appeared
    /// (layers 6→5, brightness 0.41→0); the control group of a quiet session stayed intact for the full 14s.
    /// A sheet does not nest a modal loop and the main loop keeps running, so the two SwiftUI hierarchies do not trample each other.
    private func perform(_ step: CloseStep, title: String,
                         reevaluate: @escaping () -> CloseDecision?,
                         close: @escaping () -> Void) {
        switch step {
        case .abort:
            return
        case .close:
            close()
        case .ask(let message):
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            // **"End" is not "close"**: this path really `kill`s, and the words on the button must make the user see that.
            alert.addButton(withTitle: L10n.tr("End", comment: "Close alert button; really kills the program"))
            alert.addButton(withTitle: L10n.tr("Cancel", comment: "Sheet button"))
            let finish: (NSApplication.ModalResponse) -> Void = { response in
                guard response == .alertFirstButtonReturn else { return }
                Task { @MainActor in
                    // Step aside: if MainActor tasks are still queued after the sheet closes (corresponding to
                    // the reconcilerTask in production code), yield so they run to completion first,
                    // so the model read below is "the latest right now" rather than "half new, half old".
                    await Task.yield()
                    let next = WindowCloseFlow.afterApproval(
                        approved: .confirm(message: message), reevaluate: reevaluate)
                    perform(next, title: title, reevaluate: reevaluate, close: close)
                }
            }
            if let host = NSApp.keyWindow ?? NSApp.mainWindow {
                alert.beginSheetModal(for: host, completionHandler: finish)
            } else {
                // The extreme case of not even having a window (a theoretical path): fall back to app-modal.
                // The precondition of "the main window's SwiftUI update tearing out the button" does not exist then either.
                finish(alert.runModal())
            }
        }
    }

    /// The terminal area. When the connection drops it **yields to the recovery panel**.
    ///
    /// The way out must land here, not only on the status bar: after the connection dies the terminal is blank, the title bar
    /// is empty, the sidebar is empty, and the whole UI looks dead; the small line of text on the status bar is at such a time
    /// the corner most easily overlooked (the user's own words were "it's stuck"). Take the biggest spot,
    /// and put "what happened + what to do" dead center.
    /// The pane grid: each pane is positioned absolutely by the rectangle tmux gives (design doc §50).
    ///
    /// The whole grid is centered in the container, and what is left around it is margin — cells are integers, and container pixels almost
    /// never divide evenly. **This is not the letterbox of §58.2**: that one means "the size is owned by
    /// another client" and needs a floating hint; here it is just a remainder, the normal case.
    ///
    /// The container size is the **only** size reported to tmux (`refresh-client -C`): pane views
    /// report back nothing at all, otherwise SwiftTerm's cell count computed from the frame and tmux's rectangle would differ by one cell
    /// and fight back and forth.
    /// **The parameter is "which group to draw", not implicitly "draw the focused group"**: when a group has not yet become the episode (just built,
    /// to be taken over by the next episode) what is drawn is likewise the pane grid of its own window.
    /// The base color outside the terminal grid: the grid is laid out in whole cells, so a remainder of less than one cell is left in the container (a strip each on the right and bottom), and it is also the placeholder while the group is not built yet.
    /// It must match the base color the terminal itself draws: it used to be the system `textBackgroundColor` (about #1E1E1E in dark), while the terminal following the theme draws
    /// `bgBlock` (#131315), so the remainder became two gray edges on the right and bottom (user screenshot, 2026-10-16).
    /// When not following the theme SwiftTerm's default base color is `textBackgroundColor` (`MacTerminalView` line 911), as before.
    static var terminalBackground: Color {
        TerminalPalette.followsAppTheme ? IMuxColor.bgBlock : Color(nsColor: .textBackgroundColor)
    }

    /// The terminal content area's left margin: the status strip and the command band's leftward extension both land in this margin.
    static let terminalLeadingMargin: CGFloat = 14
    /// The margins above and right of the terminal content area. The pinned top command bar extends into these two margins (`StickyCommandBar`), leaving no gap.
    static let terminalTopMargin: CGFloat = 8
    static let terminalTrailingMargin: CGFloat = 10

    private func terminal(_ group: PaneGroupController) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                Self.terminalBackground
                ForEach(group.paneIDs, id: \.self) { paneID in
                    // A pane hidden by zoom: not drawn, takes no clicks, but **stays in the view tree** — if torn down,
                    // SwiftUI would reclaim the terminal view together with its screen content, and restoring could only capture again.
                    let hidden = group.isHidden(paneID)
                    pane(paneID, in: group, container: geometry.size)
                        .opacity(hidden ? 0 : 1)
                        .allowsHitTesting(!hidden)
                        .accessibilityHidden(hidden)
                        // A hidden pane keeps its pre-zoom rectangle, which may overlap the zoomed one:
                        // the layering guarantees the visible one is always on top, without relying on NSView's pass-through for hit-testing.
                        .zIndex(hidden ? 0 : 1)
                }
                // The divider has an explicit zIndex(2), higher than panes (visible 1, hidden 0), so it can receive the mouse;
                // declaring it after the panes is not enough — once a pane has an explicit zIndex it overrides a later-declared one with the default 0.
                ForEach(group.dividers) { divider in
                    dividerHandle(divider, in: group, container: geometry.size)
                        .zIndex(2)
                }
            }
            // It reports the size of this block of the main area; only the episode's group is entitled to send `refresh-client -C`
            // (criterion in `onClientGrid` of `makePaneGroup`).
            .onChange(of: geometry.size, initial: true) { _, size in
                group.noteContainerSize(size)
            }
        }
    }

    @ViewBuilder
    private func pane(_ paneID: String, in group: PaneGroupController,
                      container: CGSize) -> some View {
        if let controller = group.controller(for: paneID),
           let box = group.frame(for: paneID, containerSize: container) {
            IMuxTerminalView(
                controller: controller,
                // Only the focused pane grabs keyboard focus when it enters the window. After a split, N views would each grab once,
                // and who wins depends on SwiftUI's creation order — the cursor would wander to another pane for no apparent reason.
                // Keyboard focus should land only on **the focused pane of the episode's group**: during an episode switch
                // the old and new groups may both be in the view tree, and without the first half that is two panes fighting for focus.
                isFocused: group === session.paneGroup && group.focusedPaneID == paneID,
                onFocusRequested: { group.focus(paneID) },
                contextMenuItems: { pointer in terminalMenu(paneID: paneID, pointer: pointer) })
                .frame(width: box.width, height: box.height)
                // Command bands, the pinned top row (spec 2026-10-16-imux-command-bands-design.md),
                // and the command status strip. The status strip is drawn in the margin to the left of the pane (the 14pt left margin `windowBlock` gives);
                // only the leftmost column's pane has a margin on its left, while a middle pane has only a one-cell divider on its left. The same goes for command bands:
                // the leftmost column extends into the margin, and the rest cover only themselves.
                .overlay(alignment: .topLeading) {
                    if let cell = group.cellSize {
                        let bleed: CGFloat = box.minX < 1 ? Self.terminalLeadingMargin : 0
                        let marks = controller.commandMarks
                        ZStack(alignment: .topLeading) {
                            ErrorLineHighlightOverlay(highlight: controller.errorHighlight, cell: cell, width: box.width)
                                .offset(x: bleed)
                                .onChange(of: commandBook?.highlightsErrorLines ?? false, initial: true) { _, on in
                                    controller.errorHighlight.isEnabled = on
                                }
                            CommandBandsOverlay(marks: marks, cell: cell, bleed: bleed)
                            InputHoverOverlay(hover: controller.inputHover, cell: cell, bleed: bleed)
                            LinkHoverOverlay(hover: controller.linkHover, cell: cell)
                                .offset(x: bleed)
                            TerminalSearchOverlay(search: controller.search, cell: cell)
                                .offset(x: bleed)
                            if box.minX < 1 {
                                CommandGutter(marks: marks, cellHeight: cell.height)
                                    .offset(x: bleed - CommandGutter.width - 2)
                            }
                            if let sticky = marks.sticky {
                                // The topmost row / rightmost column pane: the pinned command bar reaches up to the path bar and flush to the right (owner decision, 2026-10-26:
                                // a strip of base color was showing above and to the right). Middle panes cover only themselves.
                                let top: CGFloat = box.minY < 1 ? Self.terminalTopMargin : 0
                                // The pane width is taken in whole cells, leaving a remainder of less than one cell between the right edge and the container's right edge: when less than one cell (plus the divider) remains
                                // it is the rightmost column, and the remainder and the right margin are covered together, reaching to the window edge.
                                let rest = container.width - box.maxX
                                let trailing: CGFloat = rest < cell.width + 2 ? rest + Self.terminalTrailingMargin : 0
                                StickyCommandBar(sticky: sticky, cell: cell, bleed: bleed, topInset: top)
                                    .frame(width: box.width + bleed + trailing)
                                    .offset(y: -top)
                            }
                        }
                        .frame(width: box.width + bleed, height: box.height, alignment: .topLeading)
                        .offset(x: -bleed)
                    }
                }
                .offset(x: box.minX, y: box.minY)
                // Pane identity = controller instance. Switching episode must switch the NSView instance —
                // §13: never share terminal state. Without this .id(), SwiftUI considers
                // IMuxTerminalView's position in the view tree unchanged and only calls updateNSView (an empty implementation),
                // so the new controller never gets bind(sink:) and onSinkBound never fires
                // — which is exactly why the UI went all black after Phase 2's T2 merged.
                //
                // The reverse is equally important: **a pane that stays must remain the same instance**,
                // otherwise dragging a divider would tear down and rebuild the whole window's terminals. This is exactly the
                // reason `PaneGroupController.apply` reconciles incrementally rather than rebuilding.
                .id(ObjectIdentifier(controller))
        }
    }

    /// The grab handle of the divider, doubling as the visible divider and the drag preview.
    ///
    /// **Not a single command is sent during the drag**; only on release is one `resize-pane` sent.
    /// This is a deliberate deviation from §58.3 "50–100ms debounce", because the costs are asymmetric:
    /// sending one every 80ms during the drag makes **every** terminal in the window reflow once and every foreground
    /// process receive a SIGWINCH — something like vim / htop redraws the whole screen. The preview line itself already
    /// gives enough feedback.
    ///
    /// The cost is stated clearly too: during the drag **the line moves while the content does not**, which may feel floaty. This is a matter
    /// of feel that cannot be derived by reasoning and can only be judged at manual acceptance; changing to debounced sending during the drag is a **one-line**
    /// difference (move the part in `onEnded` into `onChanged` and add a throttle).
    ///
    /// The preview snaps to whole cells (`quantize`), so the line jumps cell by cell — the release point and the
    /// preview are necessarily consistent, and there is no "it looked like it stopped here, but on release it snapped elsewhere".
    @ViewBuilder
    private func dividerHandle(_ divider: PaneDivider, in group: PaneGroupController,
                               container: CGSize) -> some View {
        if let box = group.frame(forDivider: divider, containerSize: container) {
            let active = dividerDrag?.id == divider.id
            let cell = group.cellSize ?? .zero
            let shift = CGFloat(active ? (dividerDrag?.cells ?? 0) : 0)
                * (divider.axis == .column ? cell.width : cell.height)
            Rectangle()
                .fill(Color.secondary.opacity(active ? 0.5 : 0.15))
                .frame(width: box.width, height: box.height)
                .offset(x: box.minX + (divider.axis == .column ? shift : 0),
                        y: box.minY + (divider.axis == .row ? shift : 0))
                .onHover { inside in
                    if inside {
                        (divider.axis == .column
                            ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set()
                    } else if dividerDrag == nil {
                        // During a drag the mouse inevitably leaves the handle, and then the cursor **must not** switch back to an arrow.
                        NSCursor.arrow.set()
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            dividerDrag = DividerDrag(
                                id: divider.id,
                                cells: group.quantize(
                                    dragPixels(value, axis: divider.axis), axis: divider.axis))
                        }
                        .onEnded { value in
                            if let command = group.resizeCommand(
                                for: divider,
                                pixelDelta: dragPixels(value, axis: divider.axis)) {
                                session.resizePane(command.paneID, axis: command.axis,
                                                   to: command.size)
                            }
                            // Remove the preview, and let the screen wait for the new rectangle `%layout-change` brings back —
                            // tmux is the sole truth, and we do not guess its result for it (when out of range it silently clamps).
                            dividerDrag = nil
                            NSCursor.arrow.set()
                        })
        }
    }

    private func dragPixels(_ value: DragGesture.Value, axis: PaneDividerAxis) -> CGFloat {
        axis == .column ? value.translation.width : value.translation.height
    }

    /// The recovery panel. Each state shows only the ways out it needs (no sessions: restore the last sessions / new; otherwise: reconnect or re-detect).
    /// No automatic reconnect polling — in the vast majority of disconnects the tmux server itself exited,
    /// and retrying over and over against a server that has already exited is just noise (reason in `IMuxSession.reconnect`).
    private func recoveryArea(_ prompt: RecoveryPrompt) -> some View {
        ZStack {
            Color(nsColor: .textBackgroundColor)
            VStack(spacing: 14) {
                Text(prompt.title).font(.title3.weight(.semibold))
                Text(prompt.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                if let action = prompt.installAction {
                    TmuxInstallPanel(action: action, runner: tmuxInstaller) {
                        Task { await session.reconnect() }
                    }
                }
                if let mismatch = prompt.versionMismatch {
                    TmuxVersionMismatchPanel(mismatch: mismatch, session: session)
                }
                if let link = prompt.link {
                    Link(L10n.tr("Open brew.sh", comment: "tmux setup page"), destination: link)
                        .imuxHandCursor()
                }
                if let command = prompt.command {
                    RecoveryCommandView(command: command)
                }
                if let note = prompt.note {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                }
                RecoveryRestartButton(prominent: prompt.offersNewSession)
                if prompt.offersNewSession {
                    // When there is "Restore the Last Sessions" it is the primary button and New steps down a level: only one accent-colored button per page.
                    let newSession = Button(L10n.tr("New Session", comment: "Sidebar button")) { Task { await session.createFirstSession() } }
                        .controlSize(.large)
                        .imuxHandCursor()
                    if commandBook?.recoveryRestore != nil {
                        newSession.buttonStyle(.bordered)
                    } else {
                        newSession.buttonStyle(.borderedProminent)
                    }
                }
                // When tmux is unavailable it is "Check Again": reconnect re-finds tmux and reads the version, and after installing, clicking it is enough, with no need to restart iMux.
                if prompt.offersRetry {
                    Button(prompt.retryTitle) { Task { await session.reconnect() } }
                        .controlSize(.large)
                        .imuxHandCursor()
                }
            }
            .padding(40)
        }
    }
}
