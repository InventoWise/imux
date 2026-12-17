import AppKit
import CommandBook
import SwiftTerm
import SwiftUI

/// The Runbook view (the frame of spec 2026-10-22-imux-runbook-main-view-design + the content of 2026-10-22-imux-runbook-scopes-design):
/// fills the main area and replaces the terminal area, same frame as the ports view -- title bar (icon + "Runbook" + count + add + back),
/// toolbar (scope segmented control + Hidden + filter field), the restorable-session notice bar, content.
///
/// The three scopes map to three things (scopes spec §0): "Projects" brings up a batch (cards + Start All), "Frequent" finds one again (default),
/// "All" has everything. A scope holds one kind of thing: command rows; auto-backup stores sessions and appears only as a notice bar.
/// With a query the scope is ignored and everything is searched flat. The rules all live in `RunbookLayout` (pure functions, tested in CommandBook).
///
/// Interaction: a click selects and expands the detail (at most one row at a time, same as the ports view), double click / ↩ does the primary action, ↑↓ moves the selection,
/// right-click and the row-end ⋯ share one menu, Esc first clears the filter and then returns to the terminal, ⌘Z undoes hide and similar actions.
struct RunbookView: View {
    let coordinator: CommandBookCoordinator
    @Bindable var model: QuickLaunchModel

    @State private var showsManage = false
    /// The selected row (solid accent) and the expanded row are tracked separately: right-click only selects (same as the ports view). Key = `RunbookView.key`.
    @State private var selected: String?
    @State private var expanded: String?
    @State private var hovered: String?
    /// The keyboard changed the selection, so scroll to the visible row. Only ↑↓ write it: a row clicked with the mouse is already in view, and scrolling along would make the list jump.
    @State private var scrollTarget: String?
    /// Column-header sort; nil = the scope's default order. Cleared when the scope changes.
    @State private var sortKey: RunbookLayout.SortKey?
    @State private var ascending = true
    @State private var undoMonitor: Any?
    @FocusState private var filterFocused: Bool

    private var home: String { NSHomeDirectory() }

    var body: some View {
        let document = coordinator.store.document
        let content = Self.content(document, scope: coordinator.runbookScope, query: model.query,
                                   sortKey: sortKey, ascending: ascending, home: home)
        VStack(spacing: 0) {
            headerBar(document)
            IMuxSeparator(.horizontal)
            toolbar(document)
            IMuxSeparator(.horizontal)
            restoreBanner(document)
            GeometryReader { geometry in
                body(content, document: document, width: geometry.size.width)
            }
        }
        .background(IMuxColor.bgBlock)
        .onAppear {
            filterFocused = true
            installUndoMonitor()
        }
        .onDisappear(perform: removeUndoMonitor)
        .onExitCommand {
            if !model.query.isEmpty { model.query = "" } else { coordinator.session.showTerminal() }
        }
        .onChange(of: model.query) { _, _ in clearSelection() }
        .onChange(of: coordinator.runbookScope) { _, _ in
            clearSelection()
            sortKey = nil
            ascending = true
        }
    }

    /// After the query or scope changes the previously selected row is mostly gone; keeping it would let ↩ run a command that cannot be seen.
    private func clearSelection() {
        selected = nil
        expanded = nil
    }

    // MARK: - Title bar

    private func headerBar(_ document: CommandBookDocument) -> some View {
        let visible = document.entries.filter { !document.isHidden($0.id) }
        let running = Set(document.running.activeRuns.map(\.entryID))
        let runningCount = visible.filter { running.contains($0.id) }.count
        return HStack(spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: IMuxIcon.commandBook)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(IMuxColor.accent)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(L10n.tr("Runbook", comment: "Sidebar tab: saved commands"))
                    .font(IMuxMetric.ui(14, .semibold))
                    .foregroundStyle(IMuxColor.fg)
                    .padding(.horizontal, 6)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 6)
            HStack(spacing: IMuxMetric.iconGap) {
                HStack(spacing: 6) {
                    Text(L10n.tr("\(visible.count) commands", comment: "Runbook header count"))
                    if runningCount > 0 {
                        Text(verbatim: "·")
                        Circle().fill(IMuxColor.running).frame(width: 6, height: 6)
                        Text(L10n.tr("\(runningCount) running", comment: "Sidebar runbook row, accessibility"))
                    }
                }
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                .monospacedDigit()
                .foregroundStyle(IMuxColor.fg3)
                .lineLimit(1)
                Rectangle().fill(IMuxColor.sep).frame(width: 1, height: 14)
                    .padding(.horizontal, 2)
                    .accessibilityHidden(true)
                RunbookMenuButton(symbol: IMuxIcon.add, label: L10n.tr("Add", comment: "Command panel add menu"), items: addMenuItems)
                IMuxIconButton(IMuxIcon.close, label: L10n.tr("Back to Terminal", comment: "Sidebar ports row"), size: 11) {
                    coordinator.session.showTerminal()
                }
                .help(L10n.tr("Back to Terminal (Esc)", comment: "Port view"))
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .frame(height: IMuxMetric.titleBarHeight)
        .background(IMuxColor.bgSide)
    }

    private func addMenuItems() -> [BlockMenuItem] {
        [
            BlockMenuItem(title: L10n.tr("Add Command…", comment: "Command panel menu"), icon: "plus") { coordinator.presentAdd() },
            BlockMenuItem(title: L10n.tr("New Project…", comment: "Command panel menu; a project groups commands"), icon: "folder.badge.plus") { coordinator.presentNewProject(items: []) },
            .separator,
            BlockMenuItem(title: L10n.tr("Save Running Commands as Project…", comment: "Command panel menu"),
                          enabled: coordinator.isMenuActionAvailable(.saveRunningAsProject), icon: "square.and.arrow.down") {
                coordinator.presentSaveRunningAsProject()
            },
        ]
    }

    // MARK: - Toolbar

    /// On the left the scope (with counts) and the "Hidden" entry, on the right the filter field (searches all).
    private func toolbar(_ document: CommandBookDocument) -> some View {
        HStack(spacing: 10) {
            RunbookScopePicker(selection: coordinator.runbookScope, counts: Self.counts(document, home: home)) { scope in
                // Clicking a scope = wanting to browse: clear the query, otherwise the scope would not be visible after choosing it (with a query everything is searched flat).
                model.query = ""
                coordinator.runbookScope = scope
            }
            .opacity(model.trimmedQuery.isEmpty ? 1 : 0.55)
            if !document.hidden.isEmpty || !document.hideRules.isEmpty {
                Button { showsManage = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "eye.slash").font(.system(size: 10))
                        Text(Self.manageTitle(hidden: document.hidden.count, rules: document.hideRules.count))
                            .lineLimit(1)
                    }
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                    .foregroundStyle(IMuxColor.fg3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .imuxHandCursor()
                .fixedSize()
                .help(L10n.tr("Hidden commands and rules that stop recording", comment: "Runbook toolbar"))
                .popover(isPresented: $showsManage, arrowEdge: .bottom) { RunbookManageView(coordinator: coordinator) }
            }
            Spacer(minLength: 6)
            filterField
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: 36)
        .background(IMuxColor.subOn)
    }

    private var filterField: some View {
        HStack(spacing: 5) {
            Image(systemName: IMuxIcon.search)
                .font(.system(size: 10))
                .foregroundStyle(IMuxColor.fg3)
                .accessibilityHidden(true)
            TextField("", text: $model.query, prompt: Text(L10n.tr("Name, command or folder", comment: "Runbook filter placeholder")).foregroundStyle(IMuxColor.fg3))
                .textFieldStyle(.plain)
                .foregroundStyle(IMuxColor.fg)
                .focused($filterFocused)
                .onSubmit(submit)
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.downArrow) { move(1) }
                .accessibilityLabel(L10n.tr("Filter commands", comment: "Accessibility"))
            if !model.query.isEmpty {
                IMuxIconButton("xmark.circle.fill", label: L10n.tr("Clear filter", comment: "Accessibility"), size: 10, color: IMuxColor.fg3) { model.query = "" }
            }
        }
        .font(IMuxMetric.ui(IMuxMetric.fontSmall))
        .padding(.horizontal, 7)
        .frame(width: 220, height: 20)
        .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow).fill(IMuxColor.field))
        .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
            .strokeBorder(filterFocused ? IMuxColor.accentBorder : IMuxColor.sep, lineWidth: 1))
        .help(L10n.tr("Searches all commands by name, command, folder, project or session. ↑↓ to select, Return to run.", comment: "Runbook filter"))
    }

    // MARK: - Auto-backup notice bar

    @ViewBuilder
    private func restoreBanner(_ document: CommandBookDocument) -> some View {
        let existing = Set(coordinator.session.model.sessions.map(\.name))
        let restorable = Set(document.restorableBackupSessions(existing: existing).map(\.name))
        if RunbookRestoreBanner.shows(restorable: restorable, dismissed: coordinator.dismissedRestoreNames) {
            RunbookRestoreBanner(count: restorable.count,
                                 onRestore: { coordinator.presentBackupRestore() },
                                 onDismiss: { coordinator.dismissedRestoreNames = restorable },
                                 onClear: { coordinator.clearAutoBackup() })
        }
    }

    // MARK: - Content

    /// One screen of content: the flat table (Frequent / All / search results) or the project cards. Pure function, testable.
    enum Content: Equatable {
        case flat(id: String, rows: [CommandCatalog.Row], isResults: Bool)
        case projects([RunbookLayout.Group])
    }

    static func content(_ document: CommandBookDocument, scope: RunbookScope, query: String,
                        sortKey: RunbookLayout.SortKey?, ascending: Bool, home: String) -> Content {
        if let results = RunbookLayout.results(document, query: query, home: home) {
            return .flat(id: results.id, rows: RunbookLayout.sorted(results.rows, by: sortKey, ascending: ascending),
                         isResults: true)
        }
        switch scope {
        case .projects:
            return .projects(RunbookLayout.projects(document, home: home))
        case .frequent:
            return .flat(id: scope.rawValue, rows: RunbookLayout.sorted(RunbookLayout.frequent(document, home: home),
                                                                        by: sortKey, ascending: ascending), isResults: false)
        case .all:
            return .flat(id: scope.rawValue, rows: RunbookLayout.sorted(RunbookLayout.all(document, home: home),
                                                                        by: sortKey, ascending: ascending), isResults: false)
        }
    }

    static func counts(_ document: CommandBookDocument, home: String) -> [RunbookScope: Int] {
        [.projects: document.projects.count,
         .frequent: RunbookLayout.frequent(document, home: home).count,
         .all: document.entries.filter { !document.isHidden($0.id) }.count]
    }

    @ViewBuilder
    private func body(_ content: Content, document: CommandBookDocument, width: CGFloat) -> some View {
        switch content {
        case let .flat(id, rows, isResults):
            let columns = RunbookColumns.fitting(width: width)
            VStack(spacing: 0) {
                RunbookColumnHeader(columns: columns, sortKey: sortKey, ascending: ascending, onSort: sort)
                if rows.isEmpty {
                    flatEmpty(isResults: isResults, document: document)
                } else {
                    scrolling {
                        LazyVStack(spacing: 0) {
                            if isResults { resultsLabel(rows.count) }
                            rowViews(rows, group: id, columns: columns)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        case .projects(let groups):
            if groups.isEmpty {
                projectsEmpty
            } else {
                let columns = RunbookColumns.fitting(width: width - 32)
                scrolling {
                    LazyVStack(spacing: 12) {
                        ForEach(groups) { group in
                            if case .project(let projectID) = group.kind {
                                RunbookProjectCard(group: group, projectID: projectID, coordinator: coordinator) {
                                    rowViews(group.rows, group: group.id, columns: columns, goal: (projectID, group.title))
                                }
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private func scrolling<C: View>(@ViewBuilder _ content: @escaping () -> C) -> some View {
        ScrollViewReader { proxy in
            ScrollView { content() }
                .onChange(of: scrollTarget) { _, key in
                    guard let key else { return }
                    withAnimation(IMuxMetric.hover) { proxy.scrollTo(key) }
                    scrollTarget = nil
                }
        }
    }

    private func rowViews(_ rows: [CommandCatalog.Row], group: String, columns: RunbookColumns,
                          goal: (id: UUID, name: String)? = nil) -> some View {
        ForEach(rows) { row in
            let key = Self.key(group: group, entry: row.id)
            RunbookTableRow(row: row, columns: columns, isSelected: selected == key, isExpanded: expanded == key,
                            isHovered: hovered == key && selected != key && expanded != key,
                            goal: goal, coordinator: coordinator,
                            onSelect: { select(key) },
                            onHover: { hovered = $0 ? key : (hovered == key ? nil : hovered) })
                .id(key)
            if expanded == key {
                RunbookDetailView(row: row, coordinator: coordinator, goal: goal)
            }
        }
    }

    private func resultsLabel(_ count: Int) -> some View {
        Text(L10n.tr("\(count) results in all commands", comment: "Runbook search"))
            .font(IMuxMetric.ui(IMuxMetric.fontSmall, .medium))
            .foregroundStyle(IMuxColor.fg3)
            .padding(.leading, RunbookColumns.nameStart)
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    /// Column header three states: changing the column starts ascending, click again to reverse, the third click returns to the scope's default order.
    private func sort(_ key: RunbookLayout.SortKey) {
        if sortKey != key { sortKey = key; ascending = true }
        else if ascending { ascending = false }
        else { sortKey = nil; ascending = true }
    }

    // MARK: - Selection and keyboard

    /// Row key: one command can be in several projects at once, and using only the command id would light several rows together.
    static func key(group: String, entry: UUID) -> String { "\(group)|\(entry.uuidString)" }

    /// Command rows visible on screen, top to bottom (↑↓ walk along it; the project scope strings them together in card order). Pure function, testable.
    static func visibleKeys(_ content: Content) -> [(key: String, row: CommandCatalog.Row)] {
        switch content {
        case let .flat(id, rows, _): rows.map { (key(group: id, entry: $0.id), $0) }
        case .projects(let groups): groups.flatMap { group in group.rows.map { (key(group: group.id, entry: $0.id), $0) } }
        }
    }

    /// Move `delta` steps from `current`; with no selection ↓ starts from the first row and ↑ from the last, and it does not wrap at the ends (same as Finder).
    static func step(from current: String?, by delta: Int, in keys: [String]) -> String? {
        guard !keys.isEmpty else { return nil }
        guard let current, let index = keys.firstIndex(of: current) else { return delta > 0 ? keys.first : keys.last }
        return keys[min(max(index + delta, 0), keys.count - 1)]
    }

    private var currentKeys: [(key: String, row: CommandCatalog.Row)] {
        Self.visibleKeys(Self.content(coordinator.store.document, scope: coordinator.runbookScope, query: model.query,
                                      sortKey: sortKey, ascending: ascending, home: home))
    }

    private func select(_ key: String) {
        selected = key
        withAnimation(IMuxMetric.hover) { expanded = expanded == key ? nil : key }
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        guard let next = Self.step(from: selected, by: delta, in: currentKeys.map(\.key)) else { return .ignored }
        selected = next
        scrollTarget = next
        // The expanded detail follows the selection (same as the ports view's "at most one row at a time").
        if expanded != nil { expanded = next }
        return .handled
    }

    /// ↩: with a selected row do its primary action; with none selected and only one entry, do that one; when a search has no results, add the query as a new command.
    private func submit() {
        let visible = currentKeys
        let target = visible.first { $0.key == selected } ?? (visible.count == 1 ? visible.first : nil)
        if let row = target?.row {
            Task { await coordinator.perform(row.action, entryID: row.id) }
        } else if visible.isEmpty, !model.trimmedQuery.isEmpty {
            coordinator.presentAdd(prefill: model.trimmedQuery)
        }
    }

    // MARK: - Text

    /// Card head "6 commands · 3/6 running"; all running says "All running", none running says only the count.
    static func projectSummary(_ group: RunbookLayout.Group) -> String {
        let count = L10n.tr("\(group.rows.count) commands", comment: "Runbook header count")
        guard group.runningCount > 0 else { return count }
        let running = group.idleCount == 0 ? L10n.tr("All running", comment: "Project header")
            : L10n.tr("\(group.runningCount)/\(group.rows.count) running", comment: "Project header")
        return count + " · " + running
    }

    static func manageTitle(hidden: Int, rules: Int) -> String {
        [hidden > 0 ? L10n.tr("\(hidden) hidden", comment: "Command panel footer") : nil,
         rules > 0 ? L10n.tr("\(rules) not collected", comment: "Command panel footer; rules that stop recording commands") : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: - ⌘Z

    /// With the view open a local monitor intercepts ⌘Z (same approach as `ContentView.installPaneShortcutMonitor`).
    /// Not claimed when focus is in text input or the terminal: for the former ⌘Z belongs to the input field, for the latter the user is working in the terminal,
    /// and a hide done ten minutes ago must not suddenly be undone (spec §2.6). The exception is this view's own filter field when empty: it has focus as soon as it opens,
    /// and clicking the "Hide" button does not take focus away; without claiming, "Hide -> ⌘Z" would never work here; an empty field has no undoable input either.
    private func installUndoMonitor() {
        guard undoMonitor == nil else { return }
        undoMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let responder = NSApp.keyWindow?.firstResponder
            let emptyFilter = filterFocused && model.query.isEmpty
            let focusTakesKeys = (responder is NSText && !emptyFilter) || responder is TerminalView
            guard CommandPanelKeys.isUndo(modifiers: event.modifierFlags,
                                          characters: event.charactersIgnoringModifiers,
                                          focusTakesKeys: focusTakesKeys, canUndo: coordinator.canUndo) else {
                return event
            }
            coordinator.undo()
            return nil
        }
    }

    private func removeUndoMonitor() {
        if let undoMonitor { NSEvent.removeMonitor(undoMonitor) }
        undoMonitor = nil
    }
}
