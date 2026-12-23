import SwiftUI
import TmuxCore

/// Navigation list of the left sidebar (design draft view 2, revised structurally four times; it used to be the Sessions tab, and after the Runbook moved into the main area the sidebar no longer has tabs): **the full session list is laid out directly in the sidebar**.
/// Rearranged on 2026-10-28 after Warp's vertical tabs (docs.warp.dev/terminal/windows/vertical-tabs):
/// - The first row is the search bar: magnifier + borderless input field, filtering the list below in place (`SessionSearch`); the "+" at the right end = new session in ~ (⌘T unchanged),
///   right-click adds "New Session in Folder…" (⌘O). The old menu group (New Session, Port List, Runbook, three rows) was removed:
///   Ports and Runbook became two icon buttons in the title bar (`TitleBarView`);
/// - Session groups: grouped by starting directory (`#{session_path}`, see `SessionSection`). The group header is one row of small gray text, collapsible,
///   with a "+" on hover to create in that directory; one divider line between groups. The home-directory group goes first (`SessionSection.group`). Session rows are full width, not indented relative to the group header, one line of text
///   (owner choice, 2026-10-28: the directory is already in the group header, and Warp's second line would be redundant here).
/// Width follows the sidebar (draggable).
///
/// **Deviation from the design draft, one: no longer two cards "current group + OTHER SESSIONS".**
/// Manual acceptance rejected the two-card version, so it became a single full list; groups themselves were removed with spec 2026-10-15,
/// and the main area shows only the current window of the selected session:
/// - The selected session is a rounded card with a light background + thin border (after Warp; it used to be a solid accent background for the whole row with a white foreground, spec 2026-10-16 §2);
///   the connection indicator on the left was removed as redundant with the selection highlight;
/// - Order always follows `model.sessions`;
/// - No grouping: the need to show several sessions on one screen is left to tmux panes.
/// The entry to the right-click menu (Rename / Kill / Detach) stays with the list -- session-level actions exist only
/// here; the gear in the block header is the window/pane menu.
///
/// **Deviation from the design draft, two: the hint bar at the bottom is not implemented.** The draft's original text says "the activity badge needs tmux's
///    `monitor-activity`" -- this sentence is **false** for this implementation: `WindowActivity` counts
///    `%output` itself and deliberately does not depend on `monitor-activity` (reason in that class's doc: we send `-A off` to
///    invisible panes, and after the stream is closed tmux does not even read the pty, so the flag is always 0). Copying it verbatim would be
///    asking the user to change a global config on his own server in exchange for something he already has.
public struct SessionSidebar: View {
    let model: AppModel
    let activity: WindowActivity
    let health: SessionStatusBoard
    /// The pane process tree (supplementary basis for icon classification); nil when no command book is injected, going only by tmux's foreground process name.
    let processes: PaneProcesses?
    /// Actions of the session right-click menu (design draft view 7.1).
    let actions: SessionMenuActions
    /// When the ports view is open the session rows draw no selection (see `selectedSessionID`); nil = no ports view (tests).
    let ports: PortForensicsModel?
    /// Same as above while the Runbook view is open; nil = no command book (tests).
    let runbook: RunbookRowState?
    @State private var hoveredID: String?
    @State private var hoveredWindowID: String?
    /// The session being renamed in place, and its draft. At most one row at a time.
    @State private var rename = InlineRename()
    /// The window at the time rename began: on finish the guard is released on **that one**, without consulting `NSApp.keyWindow`
    /// (a sheet popping up during editing would change the key window and end would land on another window).
    @State private var renamingWindow: NSWindow?
    @State private var draft = ""
    /// Collapsed groups (key = `session_path`). Runtime state, not persisted.
    @State private var collapsed: Set<String> = []
    @State private var hoveredSection: String?
    @FocusState private var fieldFocused: Bool
    /// The search bar's query. Runtime state, not persisted.
    @State private var query = ""
    /// The row ↑↓ moved to while searching; nil = the first row.
    @State private var highlighted: SearchHit?
    @FocusState private var searchFocused: Bool
    /// Whether the list's scroll bar takes width right now (system "Always show scroll bars" and the list exceeds one screen). Reported by `ThinScrollerInstaller`.
    @State private var scrollerTakesWidth = false

    public init(model: AppModel, activity: WindowActivity, health: SessionStatusBoard,
                actions: SessionMenuActions, processes: PaneProcesses? = nil,
                ports: PortForensicsModel? = nil, runbook: RunbookRowState? = nil) {
        self.model = model
        self.ports = ports
        self.runbook = runbook
        self.activity = activity
        self.health = health
        self.actions = actions
        self.processes = processes
    }

    public var body: some View {
        let visible = SessionSearch.visible(query, sections: model.sections, snapshot: model.snapshot,
                                            collapsed: collapsed, windowsOf: model.sidebarWindows(of:))
        let targets = SessionSearch.targets(visible)
        return VStack(spacing: 0) {
            searchBar(targets: targets)
            IMuxSeparator(.horizontal)
            if model.sessions.isEmpty {
                emptyState
            } else if visible.isEmpty {
                noResults
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(visible.enumerated()), id: \.element.section.id) { index, item in
                            if index > 0 {
                                IMuxSeparator(.horizontal)
                                    .padding(.leading, Self.rowOuterInset).padding(.trailing, listTrailingInset)
                                    .padding(.top, 6)
                            }
                            sectionHeader(item.section)
                            ForEach(item.rows, id: \.session.sessionID) { entry in
                                row(entry.session, highlighted: isHighlighted(.session(entry.session.sessionID), in: targets))
                                ForEach(entry.windows) { window in
                                    windowRow(window, highlighted: isHighlighted(.window(window.windowID), in: targets))
                                }
                            }
                        }
                    }
                    .padding(.top, 2)
                    .padding(.bottom, 8)
                    // The scroll bar draws only a thin knob (owner decision, 2026-10-28); whether it takes width is reported to `scrollerTakesWidth`, which decides the list's right margin.
                    .background(ThinScrollerInstaller(takesWidth: $scrollerTakesWidth))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // When the session being edited is killed / removed, the row and the input field vanish together and no focus-loss event arrives,
        // the guard would be stuck permanently: here we end it as a fallback on list changes.
        .onChange(of: model.sessions.map(\.sessionID)) { _, ids in
            if rename.sessionsChanged(existing: ids) { releaseGuard(restoreTerminalFocus: false) }
        }
        // When the query changes the highlight goes back to the first row: the row moved to under the previous query is mostly gone.
        .onChange(of: query) { _, _ in highlighted = nil }
    }

    // MARK: - Search bar

    /// First row: magnifier + borderless input field + "+", modeled on the strip atop Warp's vertical tabs (no border, no background,
    /// a divider below separates it from the list). The left edge aligns with the icon column of the session rows.
    ///
    /// Keyboard: ↑↓ moves the highlight among the rows on screen (`SessionSearch.targets`), ↩ opens the highlighted row (first row if never moved)
    /// and clears the query; Esc clears the query first when there is one, and pressing again returns the keyboard to the terminal. No shortcut key: the ⌘K jump panel was removed,
    /// the block title bar has its own terminal search (⌘F), and this no longer takes a key (owner decision, 2026-10-28).
    ///
    /// **Does not hold `TerminalFocus`'s rename guard.** The guard is stored once per window, and sharing it with in-row rename would make them release each other;
    /// typing and ↑↓ do not change the episode, so no terminal will come to grab focus; on the contrary, ↩ opening a session needs the new terminal to get the keyboard.
    private func searchBar(targets: [SearchHit]) -> some View {
        HStack(spacing: 6) {
            Image(systemName: IMuxIcon.search)
                .font(.system(size: 12))
                .foregroundStyle(searchFocused ? IMuxColor.fg2 : IMuxColor.fg3)
                .frame(width: Self.rowIconColumn, alignment: .leading)
            TextField("", text: $query,
                      prompt: Text(L10n.tr("Search sessions…", comment: "Sidebar search placeholder"))
                          .foregroundStyle(IMuxColor.fg3))
                .textFieldStyle(.plain)
                .font(IMuxMetric.ui(IMuxMetric.fontRow))
                .foregroundStyle(IMuxColor.fg)
                .focused($searchFocused)
                .onKeyPress(.downArrow) { move(1, in: targets); return .handled }
                .onKeyPress(.upArrow) { move(-1, in: targets); return .handled }
                .onSubmit { openHighlighted(in: targets) }
                .onExitCommand { escape() }
                .accessibilityLabel(L10n.tr("Search sessions", comment: "Sidebar search, accessibility"))
            if !query.isEmpty {
                IMuxIconButton("xmark.circle.fill", label: L10n.tr("Clear filter", comment: "Accessibility"),
                               size: 11, color: IMuxColor.fg3) { query = "" }
            }
            newSessionButton
            newSessionInFolderButton
        }
        .padding(.leading, Self.rowOuterInset + Self.rowInnerInset)
        .padding(.trailing, Self.rowOuterInset - 2)
        .frame(height: 36)
        .contentShape(Rectangle())
        .onTapGesture { searchFocused = true }
    }

    /// The folder button at the far right of the search bar, right of the "+" = "New Session in Folder…" (⌘O, the same entry as the right-click of "+").
    /// The folder button that used to appear only on hover on the old "New Session" row is, after the rearrangement, left with only right-click and ⌘O; the owner asked for it to be always visible, 2026-10-28.
    private var newSessionInFolderButton: some View {
        SidebarIconButton(symbol: "folder.badge.plus",
                        help: L10n.tr("New Session in Folder… (⌘O)", comment: "Sidebar button"),
                        label: L10n.tr("New Session in Folder…", comment: "Sidebar menu")) {
            actions.newSessionInFolder()
        }
    }

    /// The "+" at the right end of the search bar: create in the home directory (`new-session -c ~`, owner decision, 2026-10-28), so the new session lands in the topmost ~ group
    /// and is visible right away. ⌘T unchanged (no `-c`, follows the group of the currently selected session, confirmed the same day); to create in another directory use the group header "+"
    /// or the folder button on the right. Right-click: New Session in ~ / New Session in Folder… (⌘O).
    private var newSessionButton: some View {
        SidebarIconButton(symbol: IMuxIcon.add,
                        help: L10n.tr("New Session in ~", comment: "Sidebar search bar + button"),
                        label: L10n.tr("New Session in ~", comment: "Sidebar search bar + button")) {
            actions.newSession(model.home)
        }
        .contextMenu {
            menuItem(L10n.tr("New Session in ~", comment: "Sidebar search bar + button"), "plus") { actions.newSession(model.home) }
            menuItem(L10n.tr("New Session in Folder…", comment: "Sidebar menu"), "folder.badge.plus") { actions.newSessionInFolder() }
        }
    }

    /// The row highlighted when there is a query: the row moved to if moved, the first row if never moved. With no query no highlight is drawn --
    /// ↩ has nowhere to open then either.
    private func isHighlighted(_ hit: SearchHit, in targets: [SearchHit]) -> Bool {
        guard !SessionSearch.normalized(query).isEmpty else { return false }
        let current = highlighted.flatMap { targets.contains($0) ? $0 : nil } ?? targets.first
        return current == hit
    }

    private func move(_ delta: Int, in targets: [SearchHit]) {
        guard !targets.isEmpty else { return }
        let index = highlighted.flatMap { targets.firstIndex(of: $0) } ?? (delta > 0 ? -1 : 0)
        highlighted = targets[(index + delta + targets.count) % targets.count]
    }

    /// ↩: open the highlighted row, clear the query, hand the keyboard to the terminal (on a session switch the new terminal grabs it itself when it enters the window;
    /// when the one chosen is the current session there is no new terminal, so hand it over explicitly here).
    private func openHighlighted(in targets: [SearchHit]) {
        guard !SessionSearch.normalized(query).isEmpty,
              let hit = highlighted.flatMap({ targets.contains($0) ? $0 : nil }) ?? targets.first else { return }
        switch hit {
        case .session(let id): actions.open(id)
        case .window(let id): actions.openWindow(id)
        }
        query = ""
        returnFocusToTerminal()
    }

    /// Esc has two stages: with a query clear it first; when already empty give the keyboard back to the terminal.
    private func escape() {
        if query.isEmpty { returnFocusToTerminal() } else { query = "" }
    }

    private func returnFocusToTerminal() {
        searchFocused = false
        if let terminal = TerminalFocus.terminal(in: NSApp.keyWindow) { _ = TerminalFocus.claim(terminal) }
    }

    /// There are sessions but none was found by the search.
    private var noResults: some View {
        VStack(spacing: 8) {
            Text(L10n.tr("No matching sessions", comment: "Sidebar search, no results"))
                .font(IMuxMetric.ui(IMuxMetric.fontRow))
                .foregroundStyle(IMuxColor.fg2)
            Text(L10n.tr("Searches session names, window names and folders.", comment: "Sidebar search, no results"))
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                .multilineTextAlignment(.center)
                .foregroundStyle(IMuxColor.fg3)
        }
        .padding()
        .frame(maxHeight: .infinity)
    }

    // MARK: - Group header

    /// Group header: directory name + collapse arrow (hover shows the full path), and on hover a "+" at the right end = create a session in that directory
    /// (`new-session -c <path>`). Lightened on 2026-10-28 (owner chose "light group header + divider"): smaller gray text,
    /// groups separated by divider lines; session rows are no longer indented relative to the group header, and the header text shares a left edge with the row icons.
    /// With a query collapsing does not count (`SessionSearch.visible` temporarily expands), and the arrow is drawn expanded too.
    private func sectionHeader(_ section: SessionSection) -> some View {
        let searching = !SessionSearch.normalized(query).isEmpty
        let isCollapsed = collapsed.contains(section.path) && !searching
        let hovered = hoveredSection == section.path
        return HStack(spacing: 4) {
            Text(section.title)
                .font(IMuxMetric.ui(IMuxMetric.fontSmall, .medium))
                .foregroundStyle(IMuxColor.fg3)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(IMuxColor.fg3)
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                .opacity(hovered || isCollapsed ? 1 : 0)
            if isCollapsed {
                Text(verbatim: String(section.sessions.count))
                    .font(IMuxMetric.mono(IMuxMetric.fontMeta))
                    .foregroundStyle(IMuxColor.fg3)
            }
            Spacer(minLength: 4)
            // Has its own hover background, same as the search bar's "+" (owner decision, 2026-10-28); the whole thing is hidden when the group header is not hovered.
            SidebarIconButton(symbol: IMuxIcon.add,
                              help: L10n.tr("New session in \(section.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))", comment: "Sidebar group + button"),
                              label: L10n.tr("New session in \(section.title)", comment: "Sidebar group + button"),
                              fontSize: 11, weight: .semibold, width: 20, height: 20) {
                actions.newSession(section.path)
            }
            .opacity(hovered ? 1 : 0)
        }
        .padding(.leading, Self.rowInnerInset)
        .padding(.trailing, Self.rowInnerInset - 4)
        .frame(height: 24)
        .padding(.leading, Self.rowOuterInset).padding(.trailing, listTrailingInset)
        .padding(.top, 4)
        .contentShape(Rectangle())
        .onHover { hoveredSection = $0 ? section.path
                                        : (hoveredSection == section.path ? nil : hoveredSection) }
        .imuxHandCursor()
        .onTapGesture {
            withAnimation(IMuxMetric.hover) {
                if isCollapsed { collapsed.remove(section.path) } else { collapsed.insert(section.path) }
            }
        }
        // Explain the grouping basis: the group name would be taken as "the directory it is in now", but it is the starting directory, which `cd` does not change.
        .help(L10n.tr("Starting folder: \(section.path)\nSessions in this group start here, and new windows start here too.\nRunning cd in the terminal doesn’t change the group. To switch groups, right-click the session and choose “Move to the Group of the Current Folder”.", comment: "Sidebar group header tooltip"))
        // Same set as the right-click menus of the terminal area and the file browser (owner decision, 2026-10-26): grouped by category, each item with an icon.
        // `RightClickMenu` instead of `.contextMenu`: the menu items are computed at the moment of the right-click, so package.json is not read on every redraw.
        .overlay(RightClickMenu(onOpen: {}, items: { groupMenuItems(section) }))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.tr("\(section.title), \(section.sessions.count) sessions", comment: "Sidebar group, accessibility"))
    }

    /// The sidebar has a single selection: when the ports view is open it is the selected destination, and session rows no longer draw selection
    /// (Finder sidebar's rule, spec 2026-10-16-imux-port-view-design §3.1).
    private var selectedSessionID: String? {
        ports?.isPanelOpen == true || runbook?.isOpen == true ? nil : model.selectedSessionID
    }


    // MARK: - session row

    /// Horizontal margin on the outer side of rows (the same edge as the card edge and the right end of the divider).
    static let rowOuterInset: CGFloat = 10
    /// When the scroll bar takes width, the right side of the list (card edge to scroll bar) is narrowed to this width: the scroll bar already separates it from the window edge,
    /// and leaving the full `rowOuterInset` looks empty (owner decision, 2026-10-28). When the scroll bar takes no width it stays `rowOuterInset`.
    static let trailingInsetBesideScroller: CGFloat = 5

    /// Right-side outer margin of the rows in the list (card, group header, window sub-row, divider). The left side is always `rowOuterInset`.
    private var listTrailingInset: CGFloat {
        scrollerTakesWidth ? Self.trailingInsetBesideScroller : Self.rowOuterInset
    }
    /// Left and right padding inside a row.
    static let rowInnerInset: CGFloat = 8
    /// Fixed width of the icon column: different SF Symbols have different glyph widths, and without a fixed width the text start would drift left and right by category.
    static let iconColumn: CGFloat = 18
    static let iconGap: CGFloat = 8
    /// Icon size and icon column of a session row. One size smaller than the icons of the menu group: the row has only one line of text, and a 15pt icon
    /// looks heavier than a 13pt monospaced title. The icon column is left-aligned: different SF Symbols have different glyph widths, and only a left edge alignment lines up with the group title.
    private static let rowIconSize: CGFloat = 12
    private static let rowIconColumn: CGFloat = 15
    private static let unreadDot: CGFloat = 8
    /// Half the cap height of the title. The unread dot puts its center on this midline of the title's first line:
    /// midline = capHeight/2 above the baseline. Computed from the title font rather than hard-coded -- the 13pt monospaced medium
    /// capHeight is about 9.3pt, half about 4.6pt; when the font size or font changes the dot follows.
    private static let titleCapMid: CGFloat =
        NSFont.monospacedSystemFont(ofSize: IMuxMetric.fontRow, weight: .medium).capHeight / 2
    /// Half the lowercase height of the title (about 3.2pt for 13pt monospaced medium). The icon aligns to this line instead: session names are mostly
    /// lowercase and digits, and placing the icon on the uppercase midline was judged too high in manual acceptance twice; moved down to the x-height midline.
    private static let titleXMid: CGFloat =
        NSFont.monospacedSystemFont(ofSize: IMuxMetric.fontRow, weight: .medium).xHeight / 2

    private func row(_ session: TmuxSessionInfo, highlighted: Bool = false) -> some View {
        let focused = session.sessionID == selectedSessionID
        // Pointer on the row (including the selected row): decides whether the trailing "…" appears. `hovered` only drives the background and is not stacked on the selected row.
        let pointerInside = hoveredID == session.sessionID
        let hovered = pointerInside && !focused
        let pane = model.activePane(in: session.sessionID)
        let category = ProcessCategory.classify(
            command: pane.map { processes?.command(of: $0.paneID, fallback: $0.currentCommand) ?? $0.currentCommand },
            descendants: pane.map { processes?.names(of: $0.paneID) ?? [] } ?? [])
        // The old second line (command · location) moved into the hover tooltip: the group header already shows the directory and the icon already expresses what is running,
        // so always showing it is redundant (user feedback). The "strayed outside the group directory" note stays in the tooltip.
        let running = pane.map {
            SessionRowText.subtitle(command: $0.currentCommand, path: $0.currentPath,
                                    base: session.path, home: NSHomeDirectory())
        } ?? ""
        // The title of an unnamed session is written as `tmux $ID`; tmux's own name (used by `tmux a -t 10`) is added to the tooltip.
        let memory = processes?.sessionMemory(paneIDs: model.paneIDs(in: session.sessionID))
        let named = SessionRowText.isDefaultName(session.name)
            ? [running, L10n.tr("tmux name \(session.name). Double-click the title to rename.", comment: "Session row tooltip")].filter { !$0.isEmpty }.joined(separator: " · ")
            : running
        // The memory breakdown is always in the tooltip; the number on the row appears only when it exceeds the threshold (spec 2026-10-16-imux-memory-design §3.2).
        let detail = [named, memory?.detail ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
        let primary: Color = IMuxColor.fg
        let unread = model.tabs(in: session.sessionID).contains { activity.hasUnseen($0.windowID) }
        // Icon, title and dot share the `firstTextBaseline` line, but icon and dot both use explicit guides
        // to align **their own centers** to the midpoint of the title's glyph height: the dot uses the uppercase midline `titleCapMid`,
        // the icon uses the lowercase midline `titleXMid` (see its comment).
        // The icon must not align by baseline: an SF Symbol's bottom edge sits on the baseline, and the glyph extends upward
        // beyond the uppercase height of 13pt monospaced text (measured too high), visually hovering above the title.
        return HStack(alignment: .firstTextBaseline, spacing: Self.iconGap) {
            // Icon column: fixed width, aligned to the title's first line by the custom guide.
            Image(systemName: category.symbol)
                .font(.system(size: Self.rowIconSize, weight: .medium))
                // Category color is only an auxiliary cue (the symbol itself carries the meaning). A selected row has a light background, and the category color is still used.
                .foregroundStyle(category.tint)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.titleXMid }
                .accessibilityLabel(category.label)
                // The status marker is a badge at the icon's lower right: takes no layout, row height is unchanged with or without a marker.
                // It used to sit on the second line; after the second line was removed it is attached to the icon.
                .overlay(alignment: .bottomTrailing) {
                    if let status = health.status(for: session.sessionID) {
                        statusMarker(status)
                            .offset(x: 4, y: 3)
                    }
                }
                .frame(width: Self.rowIconColumn, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                // Title (tail truncation), flexible space, memory badge, trailing "…".
                // The right side used to always show the session ID (when renamed); the owner changed it to not show, 2026-10-28:
                // the ID is still in the "Copy" item of the right-click / "…" menu (`SessionRowText.copyTarget`).
                // They are on the same firstTextBaseline, so the VStack's first-line baseline is still the title baseline.
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    titleView(session, primary: primary)
                    Spacer(minLength: 6)
                    if let memory, memory.showsBadge {
                        MemoryBadge(memory: memory, onAccent: false)
                            .padding(.trailing, 4)
                    }
                    moreButton(session, visible: pointerInside)
                }
            }
            // Fill the remaining width so the badge and "…" stick to the right edge; the dot (if any) comes after, with spacing following the row's iconGap.
            .frame(maxWidth: .infinity, alignment: .leading)
            if unread {
                Circle()
                    .fill(IMuxColor.accent)
                    .frame(width: Self.unreadDot, height: Self.unreadDot)
                    // Put the "baseline" capMid below the circle center, i.e. the circle center is capMid above the baseline -- independent of the diameter.
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.titleCapMid }
                    .accessibilityLabel(L10n.tr("Unread output", comment: "Session row, accessibility"))
            }
        }
        .padding(.horizontal, Self.rowInnerInset)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: Self.cardRadius)
            .fill(rowFill(focused: focused, hovered: hovered)))
        .overlay(RoundedRectangle(cornerRadius: Self.cardRadius)
            .strokeBorder(rowBorder(focused: focused, highlighted: highlighted), lineWidth: 1))
        .help(detail)
        .padding(.leading, Self.rowOuterInset).padding(.trailing, listTrailingInset)
        .contentShape(Rectangle())
        .onHover { hoveredID = $0 ? session.sessionID
                               : (hoveredID == session.sessionID ? nil : hoveredID) }
        .animation(IMuxMetric.hover, value: pointerInside)
        .imuxHandCursor()
        .onTapGesture { actions.open(session.sessionID) }
        // The same native menu as the trailing "…" (`menuItems`): SwiftUI `.contextMenu` cannot draw the red text and light-red hover background of dangerous items.
        .overlay(RightClickMenu(onOpen: {}, items: { menuItems(for: session) }))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(focused ? [.isSelected, .isButton] : .isButton)
    }

    /// Status marker: failed = red exclamation circle, exited = orange stop circle, error while running = red exclamation triangle
    /// (the program is still alive, distinguished from "failed" by a different shape; system semantic colors, no new token).
    private func statusMarker(_ status: SessionStatus) -> some View {
        let (symbol, tint): (String, Color) = switch status {
        case .failed: ("exclamationmark.circle.fill", .red)
        case .exited: ("stop.circle.fill", .orange)
        case .errorOutput: ("exclamationmark.triangle.fill", .red)
        }
        return Image(systemName: symbol)
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(tint)
            // The badge is laid over the icon: a ring of sidebar background color separates it from the icon.
            .background(Circle().fill(IMuxColor.bgSide).padding(-1.5))
            .help(status.tooltip)
            .accessibilityLabel(status.tooltip)
    }

    /// Title: plain text normally, a double click turns it into an input field (in-row rename).
    ///
    /// `TapGesture(count: 2)` is not used: SwiftUI's double-tap recognizer waits the whole double-click interval before deciding "not a double click",
    /// and a child view gesture takes priority over the ancestor's single click, so a single click on the title would be delayed by about half a second, and on a double click the row's single click might
    /// not fire at all. Here only an ordinary single click is placed: every click immediately opens / selects the session,
    /// and the second click is recognized by `NSApp.currentEvent?.clickCount == 2`, which additionally opens the input field.
    @ViewBuilder
    private func titleView(_ session: TmuxSessionInfo, primary: Color) -> some View {
        let font = IMuxMetric.mono(IMuxMetric.fontRow, .medium)
        if rename.editingID == session.sessionID {
            TextField(L10n.tr("Name", comment: "Rename field placeholder"), text: $draft)
                .textFieldStyle(.plain)
                .font(font)
                .foregroundStyle(primary)
                .focused($fieldFocused)
                .onSubmit { commitRename(session) }
                // Esc cancels. macOS's field editor handles Esc via cancelOperation:,
                // `onExitCommand` may not receive it, so the main path is `onKeyPress(.escape)`;
                // both are kept, `endEditing` is idempotent, so repeated triggering is harmless.
                .onKeyPress(.escape) { endEditing(); return .handled }
                .onExitCommand { endEditing() }
                // The row is removed from the view tree (including after commit): fallback release, idempotent.
                // End only "itself": after switching to rename another row, the disappearance of the old row must not end the new row's editing.
                .onDisappear {
                    if rename.end(for: session.sessionID) { releaseGuard(restoreTerminalFocus: false) }
                }
                // Losing focus also cancels (choice: cancel rather than commit -- clicking elsewhere reads more like "never mind",
                // and the cost of an accidental rename is larger than losing one input). On commit editingID is cleared first, so it never gets here.
                .onChange(of: fieldFocused) { _, focused in
                    if !focused && rename.editingID == session.sessionID { endEditing(restoreTerminalFocus: false) }
                }
                .onAppear {
                    fieldFocused = true
                    // Select all after prefilling: SwiftUI's TextField does not select all automatically on focus.
                    // Wait one beat for the field editor to settle before sending selectAll.
                    Task { @MainActor in
                        NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                    }
                }
        } else {
            titleText(session, primary: primary)
                .font(font)
                .lineLimit(1)
                .contentShape(Rectangle())
                .imuxHandCursor()
                .onTapGesture {
                    actions.open(session.sessionID)
                    if NSApp.currentEvent?.clickCount == 2 { beginEditing(session) }
                }
        }
    }

    private func beginEditing(_ session: TmuxSessionInfo) {
        draft = session.name
        // The terminal must not grab the keyboard during rename: `TerminalFocus.claim` refuses while isRenaming,
        // otherwise an episode rebuild landing at just that moment would steal the input field's focus (this is exactly what the primitive was designed for).
        if rename.begin(session.sessionID), let window = NSApp.keyWindow {
            renamingWindow = window
            TerminalFocus.beginRenaming(window)
        }
    }

    /// End editing (shared by commit and cancel): release the guard, and give the keyboard back to the terminal --
    /// otherwise nothing happens when the user keeps typing after renaming (the symptom in the TerminalFocus header comment).
    /// Do not return focus on a focus-loss cancel: the user clicked elsewhere, and forcing the keyboard back to the terminal would steal what they just clicked.
    private func endEditing(restoreTerminalFocus: Bool = true) {
        if rename.end() { releaseGuard(restoreTerminalFocus: restoreTerminalFocus) }
    }

    /// Release the guard on the window recorded at the start (called only when `InlineRename` judges "it really should be released").
    private func releaseGuard(restoreTerminalFocus: Bool) {
        guard let window = renamingWindow else { return }
        renamingWindow = nil
        TerminalFocus.endRenaming(window)
        if restoreTerminalFocus, let terminal = TerminalFocus.terminal(in: window) {
            TerminalFocus.claim(terminal)
        }
    }

    private func commitRename(_ session: TmuxSessionInfo) {
        let name = SessionRename.normalized(draft: draft, current: session.name)
        endEditing()
        if let name { actions.renameTo(session.sessionID, name) }
    }


    /// Sub-rows listed under a session when it has >= 2 windows (spec 2026-10-15 §1 rule 3).
    /// After the grid was removed, this is the only visible entry to the 2nd window.
    ///
    /// The same two columns and margins as the session row (owner decision, 2026-10-24: sub-rows were not aligned with the menu items): the ordinal goes in the icon column, right-aligned,
    /// the window name aligns with the left edge of the session name; the hover / selected background has the same width and corner radius as the session row.
    /// The font is one size smaller than the title (12 vs 13), a subordinate relationship; selected = neutral light background + bold, no accent --
    /// accent is reserved for session rows, and using accent on both levels would make it impossible to tell whose child is whose.
    private func windowRow(_ window: TmuxWindowInfo, highlighted: Bool = false) -> some View {
        // Counts as "current" only when the session it belongs to is selected: when another session is selected it must not stay lit here.
        let current = window.sessionID == selectedSessionID && window.windowID == model.selectedWindowID
        let hovered = hoveredWindowID == window.windowID && !current
        return HStack(alignment: .firstTextBaseline, spacing: Self.iconGap) {
            Text(verbatim: "\(window.index)")
                .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                .monospacedDigit()
                .foregroundStyle(IMuxColor.fg3)
                .frame(width: Self.rowIconColumn, alignment: .trailing)
            Text(window.name)
                .font(IMuxMetric.mono(IMuxMetric.fontBody, current ? .semibold : .regular))
                .foregroundStyle(current ? IMuxColor.fg : IMuxColor.fg2)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Self.rowInnerInset)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
            .fill(current ? IMuxColor.sel : (hovered ? IMuxColor.tabHover : Color.clear)))
        .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
            .strokeBorder(highlighted ? IMuxColor.accentBorder : Color.clear, lineWidth: 1))
        .padding(.leading, Self.rowOuterInset).padding(.trailing, listTrailingInset)
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .help(window.name)
        .onHover { hoveredWindowID = $0 ? window.windowID
                                      : (hoveredWindowID == window.windowID ? nil : hoveredWindowID) }
        .animation(IMuxMetric.hover, value: hovered)
        .imuxHandCursor()
        .onTapGesture { actions.openWindow(window.windowID) }
        // Sub-rows used to have no right-click menu, and windows created elsewhere could neither be closed nor renamed (owner decision, 2026-10-24).
        // Sub-rows appear only when the session has >= 2 windows, so the one closed will never be the last.
        .contextMenu {
            menuItem(L10n.tr("Rename…", comment: "Session menu"), "pencil") { actions.renameWindow(window.windowID) }
            menuItem(L10n.tr("Move to Its Own Session", comment: "Window menu"), "macwindow.badge.plus") { actions.moveWindowToNewSession(window.windowID) }
            Divider()
            menuItem(L10n.tr("Close Window…", comment: "Window menu"), "xmark.circle", role: .destructive) { actions.closeWindow(window.windowID) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(current ? [.isSelected, .isButton] : .isButton)
    }

    /// Corner radius of the session card: one size bigger than the menu rows, so a selection reads as a card (after Warp).
    static let cardRadius: CGFloat = 6

    /// Selected = light-background card (after Warp's vertical tabs; it used to be a solid accent background for the whole row with a white foreground --
    /// a solid blue block among twenty-odd rows on a screen is too heavy; the owner asked on 2026-10-28 to follow Warp).
    /// hover (`--tabHover`, neutral, weakest) is only a pass-by and is **not stacked on the selected row** -- the call site already sets
    /// the selected row's `hovered` to false.
    private func rowFill(focused: Bool, hovered: Bool) -> Color {
        if focused { return IMuxColor.sel }
        if hovered { return IMuxColor.tabHover }
        return .clear
    }

    /// Thin border of the selected card (after Warp); the row the keyboard moved to while searching gets an accent border -- ↩ opens exactly it.
    private func rowBorder(focused: Bool, highlighted: Bool) -> Color {
        if highlighted { return IMuxColor.accentBorder }
        if focused { return IMuxColor.blockBorder }
        return .clear
    }

    /// **Uses a native `contextMenu` rather than a hand-drawn floating layer.** The design draft draws a hand-drawn 252pt menu,
    /// with sub-descriptions and a shortcut-key column. What the native menu brings: keyboard navigation, VoiceOver reading, edge flipping,
    /// close on outside click -- all already done, and hand-drawing would mean rewriting them and necessarily missing a few.
    ///
    /// **The sub-description is not lost, it is merged into the title.** "(stops all programs in it)" is load-bearing safety information,
    /// not decoration: a menu item that only says "Kill Session" would be far more dangerous than the current one. A native menu item cannot hold
    /// two lines, so let it be one line. The parenthetical of "Detach other terminals" states the purpose (fixing a shrunken screen);
    /// that programs keep running is covered in the code comment below and the spec.
    ///
    /// Right-click (`RightClickMenu`) and the trailing "…" (`moreButton`) pop the same native `NSMenu`, sharing this set of items.
    /// "Kill Session…" is marked `destructive`: red text, light-red hover background (`DestructiveMenuItemView`, owner decision, 2026-10-28).
    private func menuItems(for session: TmuxSessionInfo) -> [BlockMenuItem] {
        // The menu shows the target; what is copied adds one rule for the agent it is pasted to (`SessionRowText.agentHandoff`).
        // The row does not show the ID (owner decision, 2026-10-28); this item is where to see and copy the ID.
        // Groups (owner decision, 2026-10-26, same as the terminal-area right-click menu): organize (rename, regroup) / copy / connection and kill.
        let target = SessionRowText.copyTarget(name: session.name, sessionID: session.sessionID)
        var items = [BlockMenuItem(title: L10n.tr("Rename…", comment: "Session menu"), icon: "pencil") { actions.rename(session.sessionID) }]
        // Look for package.json by starting directory (`#{session_path}`, the same one grouping uses); run in this session's active pane.
        if let scripts = actions.packageScripts(session.path, session.sessionID) { items.append(scripts) }
        if let stop = actions.stopForeground(session.sessionID) { items.append(stop) }
        // No "Add Window" (owner decision, 2026-10-17): the main area shows only the session's current window and has no window tabs,
        // a window added would displace the original one, and the UI would not show the old one is still there. For another terminal use "New Session";
        // sessions that already have several windows in tmux list sub-rows below, and clicking a sub-row switches.
        // Only for the one the control connection is attached to (= the selected) session: changing another session would switch the connection over
        // (`IMuxSession.adoptDirectory`). Does not appear when the current directory is the starting directory.
        if session.sessionID == selectedSessionID,
           let target = SessionHome.adoptTarget(currentPath: model.activePane(in: session.sessionID)?.currentPath,
                                                home: session.path) {
            items.append(BlockMenuItem(title: L10n.tr("Move to the Group of the Current Folder (\(target.replacingOccurrences(of: NSHomeDirectory(), with: "~")))", comment: "Session menu"),
                                       icon: "tray.and.arrow.down") {
                actions.adoptDirectory(session.sessionID, target)
            })
        }
        items += [.separator,
                  BlockMenuItem(title: L10n.tr("Copy \(target)", comment: "Session menu; argument is the session target"), icon: "doc.on.doc") {
                      NSPasteboard.general.clearContents()
                      NSPasteboard.general.setString(SessionRowText.agentHandoff(name: session.name, sessionID: session.sessionID), forType: .string)
                  },
                  .separator]
        // Appears only when other terminals are actually connected. tmux sizes a window by the smallest of all connected terminals,
        // so another connected terminal shrinks iMux's picture; after detaching them the programs keep running.
        let others = SessionMenuRule.otherClients(
            attached: session.attachedClients,
            isSelected: session.sessionID == selectedSessionID)
        if others > 0 {
            items.append(BlockMenuItem(title: L10n.tr("Detach \(others) Other Terminals (Fixes a Shrunken Screen)", comment: "Session menu"),
                                       icon: "rectangle.portrait.and.arrow.right") {
                actions.detachOthers(session.sessionID)
            })
        }
        items.append(BlockMenuItem(title: L10n.tr("Kill Session…", comment: "Block title bar close button; asks first"), destructive: true, icon: "xmark.circle") {
            actions.kill(session.sessionID)
        })
        return items
    }

    private func groupMenuItems(_ section: SessionSection) -> [BlockMenuItem] {
        var items = [BlockMenuItem(title: L10n.tr("New Session in This Folder", comment: "Sidebar group menu"), icon: "plus") {
            actions.newSession(section.path)
        }]
        if let scripts = actions.packageScripts(section.path, nil) { items.append(scripts) }
        items += [
            .separator,
            BlockMenuItem(title: L10n.tr("Copy Path", comment: "Sidebar group menu"), icon: "link") {
                PathMenu.copy(section.path)
            },
            FileCommands.showInFinder(section.path),
        ]
        return items
    }

    /// One right-click menu item: SF Symbol at the start of the row (`Label`, macOS draws it as a leading icon in the menu).
    private func menuItem(_ title: String, _ icon: String, role: ButtonRole? = nil,
                          action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) { Label(title, systemImage: icon) }
    }

    /// The trailing "…" of a row: clicking opens the right-click menu (the same `menuItems`), giving people who do not know they can right-click a
    /// visible entry (owner decision, 2026-10-28).
    /// - **Always takes its space**, merely transparent and unclickable when the pointer is not on the row: its appearing does not push the memory badge (owner decision, 2026-10-28).
    /// - The button has its own hover background (`RunbookMenuButton`; the label of a SwiftUI `Menu` cannot draw a hover background).
    /// - 20pt square, 3pt trimmed from the layout height above and below: the hover background still draws 20pt and the row height is not stretched (title row about 16pt).
    /// - Aligned to the same lowercase midline guide as the icon (see `titleXMid`).
    private func moreButton(_ session: TmuxSessionInfo, visible: Bool) -> some View {
        let xMid = Self.titleXMid  // take it out first: the alignment closure is Sendable and cannot read a static property on the main actor directly
        return RunbookMenuButton(symbol: IMuxIcon.more, label: L10n.tr("More Actions", comment: "Block title bar menu"),
                                 items: { menuItems(for: session) }, side: 20)
            .padding(.vertical, -3)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + xMid }
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }

    /// Title text. For an unrenamed session (tmux's default pure-digit name) showing just one digit is too bland and does not say
    /// who it is: rewritten as `tmux $<ID>` -- consistent with what right-click "Copy" gives
    /// (`SessionRowText.copyTarget`), and the ID does not change after a rename.
    /// "tmux" in the secondary color, `$ID` in the primary color; tmux's original name goes into the row's hover tooltip (`tmux a -t 10` uses it).
    private func titleText(_ session: TmuxSessionInfo, primary: Color) -> Text {
        guard SessionRowText.isDefaultName(session.name) else {
            return Text(session.name).foregroundStyle(primary)
        }
        return Text(verbatim: "tmux ")
            .foregroundStyle(IMuxColor.fg2)
            + Text(verbatim: session.sessionID).foregroundStyle(primary)
    }

    /// The empty state is the product's first impression (design doc §53 Case 0).
    /// When an incremental user first opens it there is not a single session on the machine, and it cannot be a blank page here.
    /// The copy follows the connection state (`SidebarEmptyState`): when tmux is not installed it must not tell people to type `tmux new` in a terminal.
    private var emptyState: some View {
        let state = SidebarEmptyState(status: model.status)
        return VStack(spacing: 8) {
            Text(state.title)
                .font(IMuxMetric.ui(IMuxMetric.fontRow))
                .foregroundStyle(IMuxColor.fg2)
            if let detail = state.detail {
                Text(detail)
                    .font(state.detailIsCommand ? IMuxMetric.mono(IMuxMetric.fontSmall) : IMuxMetric.ui(IMuxMetric.fontSmall))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(IMuxColor.fg3)
            }
        }
        .padding()
        .frame(maxHeight: .infinity)
    }
}

/// The sidebar's icon button (the search bar's "+" and new-in-folder, the group header's "+"): on hover the foreground brightens and the background becomes `IMuxColor.sel`.
/// Default 26×22 hit area (search bar); the group header's is one size smaller. Each button tracks its own hover, so two adjacent ones do not light together.
private struct SidebarIconButton: View {
    let symbol: String
    let help: String
    let label: String
    var fontSize: CGFloat = 13
    var weight: Font.Weight = .medium
    var width: CGFloat = 26
    var height: CGFloat = 22
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: fontSize, weight: weight))
                .foregroundStyle(hovering ? IMuxColor.fg : IMuxColor.fg2)
                .frame(width: width, height: height)
                .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusMenuItem)
                    .fill(hovering ? IMuxColor.sel : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        .onHover { hovering = $0 }
        .animation(IMuxMetric.hover, value: hovering)
        .help(help)
        .accessibilityLabel(label)
    }
}

/// The category icon tint is in the view layer: `SessionRowStyle.swift` is a pure rules file and does not depend on UI (spec §5).
extension ProcessCategory {
    /// Icon tint. Uses macOS system semantic colors (adapting to light / dark mode), as an **auxiliary cue**:
    /// the meaning is carried by the symbol itself, and color-blind users do not rely on color. Idle shell and other programs share the quiet
    /// secondary color -- "not doing anything" should be the least eye-catching one. In a selected row the icon is always white (see sidebar).
    var tint: Color {
        switch self {
        case .idleShell, .other: IMuxColor.fg2
        case .remote: .blue
        case .tunnel: .teal
        case .aiAssistant: .purple
        case .devServer: .green
        case .editor: .orange
        case .monitor: .pink
        case .container: .indigo
        case .database: .yellow
        }
    }
}


/// The two lines of text when the left column has no session. Pure function: split by connection state, saying the same thing as the terminal-area recovery page (`RecoveryPrompt`).
struct SidebarEmptyState: Equatable {
    let title: String
    let detail: String?
    /// The second line is a command (shown monospaced).
    let detailIsCommand: Bool

    init(status: ConnectionStatus) {
        switch status {
        case .tmuxUnavailable:
            title = L10n.tr("tmux is needed first", comment: "Sidebar empty state")
            detail = L10n.tr("Install steps are on the right.", comment: "Sidebar empty state")
            detailIsCommand = false
        case .versionMismatch:
            title = L10n.tr("tmux versions don't match", comment: "Sidebar empty state")
            detail = L10n.tr("Options are on the right.", comment: "Sidebar empty state")
            detailIsCommand = false
        case .failed:
            title = L10n.tr("Not connected to tmux", comment: "Sidebar empty state")
            detail = L10n.tr("You can reconnect on the right.", comment: "Sidebar empty state")
            detailIsCommand = false
        case .idle, .connecting:
            title = L10n.tr("Connecting to tmux…", comment: "Sidebar empty state")
            detail = nil
            detailIsCommand = false
        case .noSessions, .connected:
            title = L10n.tr("No sessions yet", comment: "Sidebar empty state")
            detail = L10n.tr("Start one in a terminal with tmux new -s <name>", comment: "Sidebar empty state")
            detailIsCommand = true
        }
    }
}
