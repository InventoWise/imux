import AppKit
import PortForensics
import SwiftUI

/// Ports view (spec 2026-10-16-imux-port-view-design): fills the main area, same outer frame as a terminal block --
/// title bar (icon + "Ports" + count and time + refresh + back), command bar (underlying command + filter field), table.
///
/// The ports view is essentially a graphical version of `lsof -nP -iTCP -sTCP:LISTEN`, so the command bar shows the command verbatim.
/// Clicking a row expands `PortDetailView` under it (one port's conclusion, process and actions); at most one row at a time.
struct PortsView: View {
    let model: PortForensicsModel
    @State private var query = ""
    /// Action receipt (result of stop / restart / end process): shown under the action row of the expanded detail, cleared when switching ports.
    /// The old bottom status bar was removed (owner decision, 2026-10-16): the copy receipt became a bubble, leaving only action results, which should sit next to the buttons.
    @State private var lastMessage: String?
    /// The "Copied" bubble: pops up at the mouse and disappears after 1.2 seconds (owner decision, 2026-10-16: the copy receipt does not go into the bottom status bar).
    @State private var copied: CopiedBubble?
    @State private var viewOrigin: CGPoint = .zero
    @State private var hoveredRow: String?
    /// The row highlighted in blue. Separate from "expanded" (owner decision, 2026-10-16): right-click only selects, left-click selects and expands / collapses.
    @State private var highlightedRow: String?
    /// Ascending port number by default (owner decision, 2026-10-25); the original default order (in-pane first) applies only when the three-state header sort is clicked back to "none".
    @State private var sortKey: PortListingModel.SortKey? = .port
    @State private var ascending = true
    @FocusState private var filterFocused: Bool

    private var listing: PortListingModel { model.listing }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            IMuxSeparator(.horizontal)
            commandBar
            IMuxSeparator(.horizontal)
            columnHeader
            ScrollView {
                LazyVStack(spacing: 0) {
                    if let port = extraPort { extraRow(port) }
                    Color.clear.frame(height: 4)
                    ForEach(visibleRows) { row in
                        tableRow(row)
                        if model.selectedPort == row.port, firstRowID(of: row.port) == row.id { detail }
                    }
                    emptyState
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(IMuxColor.bgBlock)
        .overlay { copiedBubble.animation(IMuxMetric.hover, value: copied) }
        .background(GeometryReader { geometry in
            Color.clear.onChange(of: geometry.frame(in: .global).origin, initial: true) { _, origin in
                viewOrigin = origin
            }
        })
        .onAppear { filterFocused = true }
        // Opened from a conflict entry point: fill in that port (`initial` catches it when the view has just been created, onChange when it is already open).
        .onChange(of: model.pendingFilter, initial: true) { _, filter in
            guard let filter else { return }
            query = filter
            model.pendingFilter = nil
        }
        .onExitCommand {
            if !query.isEmpty { query = "" } else { model.closePanel() }
        }
        .onChange(of: model.selectedPort) { _, port in
            lastMessage = nil
            // The row expanded by the conflict banner's "View" or Return in the filter field is also the selected row.
            if let port, let id = firstRowID(of: port) { highlightedRow = id }
        }
    }

    // MARK: - Title bar

    private var headerBar: some View {
        HStack(spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: IMuxIcon.ports)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(IMuxColor.accent)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(L10n.tr("Ports", comment: "Sidebar row"))
                    .font(IMuxMetric.ui(14, .semibold))
                    .foregroundStyle(IMuxColor.fg)
                    .padding(.horizontal, 6)
            }
            Spacer(minLength: 6)
            HStack(spacing: IMuxMetric.iconGap) {
                stats
                Rectangle().fill(IMuxColor.sep).frame(width: 1, height: 14)
                    .padding(.horizontal, 2)
                    .accessibilityHidden(true)
                IMuxIconButton(IMuxIcon.refresh, label: L10n.tr("Refresh", comment: "Port view"), size: 12) { model.refreshAll() }
                    .help(L10n.tr("Refresh (refreshes every 4 seconds while visible)", comment: "Port view"))
                IMuxIconButton(IMuxIcon.close, label: L10n.tr("Back to Terminal", comment: "Sidebar ports row"), size: 11) { model.closePanel() }
                    .help(L10n.tr("Back to Terminal (Esc)", comment: "Port view"))
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .frame(height: IMuxMetric.titleBarHeight)
        .background(IMuxColor.bgSide)
    }

    /// "14 listeners · 20:19:12". When a background refresh fails the time is replaced by an amber triangle + reason (hover for the full text).
    @ViewBuilder
    private var stats: some View {
        HStack(spacing: 6) {
            if listing.lastUpdated != nil {
                Text(L10n.tr("\(listing.rows.count) listening", comment: "Port view count"))
            }
            if let failure = listing.lastFailure {
                HStack(spacing: 4) {
                    WarningTriangle(size: 10)
                    Text(verbatim: listing.lastUpdated.map { Self.stamp($0) } ?? L10n.tr("Check failed", comment: "Port view"))
                }
                .help(L10n.tr("The last check failed: \(failure)", comment: "Port view"))
            } else if let at = listing.lastUpdated {
                Text(verbatim: Self.stamp(at)).monospacedDigit()
                    .help(L10n.tr("When this list was taken", comment: "Port view"))
            }
        }
        .font(IMuxMetric.mono(IMuxMetric.fontSmall))
        .foregroundStyle(IMuxColor.fg3)
        .lineLimit(1)
    }

    private static func stamp(_ date: Date) -> String { date.formatted(date: .omitted, time: .standard) }

    // MARK: - Command bar

    private var commandBar: some View {
        HStack(spacing: 8) {
            Button {
                copy(PortInspector.listAllDisplayCommand)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "terminal")
                        .font(.system(size: 11))
                        .foregroundStyle(IMuxColor.fg3)
                    Text(verbatim: PortInspector.listAllDisplayCommand)
                        .foregroundStyle(IMuxColor.fg2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .imuxHandCursor()
            .help(L10n.tr("This table comes from this command. Click to copy.", comment: "Port view"))
            Spacer(minLength: 6)
            filterField
        }
        .font(IMuxMetric.mono(IMuxMetric.fontSmall))
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(height: IMuxMetric.blockCwdHeight)
        .background(IMuxColor.subOn)
    }

    private var filterField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10))
                .foregroundStyle(IMuxColor.fg3)
            TextField("", text: $query, prompt: Text(L10n.tr("Port or process", comment: "Port view filter placeholder")).foregroundStyle(IMuxColor.fg3))
                .textFieldStyle(.plain)
                .foregroundStyle(IMuxColor.fg)
                .focused($filterFocused)
                .onSubmit(submitQuery)
            if !query.isEmpty {
                IMuxIconButton("xmark.circle.fill", label: L10n.tr("Clear filter", comment: "Accessibility"), size: 10, color: IMuxColor.fg3) { query = "" }
            }
        }
        .font(IMuxMetric.mono(IMuxMetric.fontSmall))
        .padding(.horizontal, 7)
        .frame(width: 180, height: 20)
        .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow).fill(IMuxColor.field))
        .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
            .strokeBorder(filterFocused ? IMuxColor.accentBorder : IMuxColor.sep, lineWidth: 1))
        .help(L10n.tr("Filter by port prefix or process name. Type a port that isn't listed and press Return to check it alone.", comment: "Port view filter"))
    }

    /// Return: if the list has this port, expand it; otherwise query it on its own (so it can say nobody is listening / it belongs to another user).
    private func submitQuery() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard let port = Int(q), (1...65535).contains(port) else { return }
        model.openPanel(port: port)
    }

    // MARK: - Table

    /// Column widths. Row = outer margin 6 + inner padding 8 + disclosure arrow 16 -> port column starts at 30; the header cells fill with the same widths.
    private enum Column {
        static let lead: CGFloat = 30
        static let port: CGFloat = 64
        static let process: CGFloat = 132
        static let pid: CGFloat = 64
        static let address: CGFloat = 170
        static let trail: CGFloat = 14
        static let rowHeight: CGFloat = 26
    }

    private var visibleRows: [PortListingModel.Row] {
        PortListingModel.sorted(PortListingModel.filter(listing.rows, query: query), by: sortKey, ascending: ascending)
    }

    /// The expanded port is not in the list (queried by Return in the filter field, or reached from the conflict banner after nobody listens anymore): a separate row at the top of the table.
    private var extraPort: Int? {
        guard let port = model.selectedPort, !listing.rows.contains(where: { $0.port == port }) else { return nil }
        return port
    }

    /// When one port has several listeners the detail hangs under the first row only (the detail itself is segmented by listener).
    private func firstRowID(of port: Int) -> String? { visibleRows.first { $0.port == port }?.id }

    /// Column headers are clickable for sorting, same style as the file browser (`SortHeaderCell`): hover shades the whole cell, the current column carries a direction arrow,
    /// click again to reverse; the third click returns to the default order (in-pane first).
    private var columnHeader: some View {
        HStack(spacing: 0) {
            sortHeader("PORT", .port, insets: EdgeInsets(top: 0, leading: Column.lead, bottom: 0, trailing: 4))
                .frame(width: Column.lead + Column.port)
            sortHeader("PROCESS", .process, insets: EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                .frame(width: Column.process)
            sortHeader("PID", .pid, insets: EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                .frame(width: Column.pid)
            sortHeader("OWNER", .owner, insets: EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                .frame(maxWidth: .infinity)
            sortHeader("ADDRESS", .address, insets: EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: Column.trail))
                .frame(width: Column.address + Column.trail)
        }
        .font(IMuxMetric.mono(IMuxMetric.fontMicro))
        .kerning(0.2)
        .frame(height: 22)
        .overlay(alignment: .bottom) { IMuxSeparator(.horizontal) }
    }

    private func sortHeader(_ title: String, _ key: PortListingModel.SortKey, insets: EdgeInsets) -> some View {
        SortHeaderCell(title: title, active: sortKey == key, ascending: ascending, alignment: .leading,
                       insets: insets, divider: key != .port) {
            if sortKey != key { sortKey = key; ascending = true }
            else if ascending { ascending = false }
            else { sortKey = nil; ascending = true }
        }
    }

    /// The row shell is the same as the file browser's: selected = solid accent background with white text, hover only a light background, rounded corners inset.
    /// A row that is expanded but not selected (right-click selected another row) uses a light accent background, still joined with the detail below into one card.
    private func tableRow(_ row: PortListingModel.Row) -> some View {
        let selected = highlightedRow == row.id
        let expanded = model.selectedPort == row.port
        let hovered = hoveredRow == row.id && !selected && !expanded
        return Button {
            highlightedRow = row.id
            toggle(row.port)
        } label: {
            HStack(spacing: 0) {
                disclosure(expanded: expanded, onAccent: selected)
                Text(verbatim: "\(row.port)")
                    .fontWeight(.semibold)
                    .foregroundStyle(selected ? .white : IMuxColor.fg)
                    .frame(width: Column.port, alignment: .leading)
                Text(row.entry.listener.commandName)
                    .foregroundStyle(selected ? .white : IMuxColor.fg)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(width: Column.process, alignment: .leading)
                Text(verbatim: "\(row.entry.listener.pid)")
                    .frame(width: Column.pid, alignment: .leading)
                attribution(row, selected: selected)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(PortDetailView.uniqueAddresses(row.entry.addresses).joined(separator: " "))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(width: Column.address, alignment: .leading)
            }
            .font(IMuxMetric.mono(IMuxMetric.fontSmall))
            .monospacedDigit()
            .foregroundStyle(selected ? Color.white.opacity(0.8) : IMuxColor.fg3)
            .padding(.leading, 8).padding(.trailing, 8)
            .frame(height: Column.rowHeight)
            .background(UnevenRoundedRectangle(cornerRadii: rowCorners(selected: expanded))
                .fill(selected ? IMuxColor.accent : (expanded ? IMuxColor.accentBg : (hovered ? IMuxColor.sel : .clear))))
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        // Right-click: copy items and "Show Program in Finder" (it used to be in the detail's ⋯; the owner asked to move it here, 2026-10-16).
        // Right-click selects this row first and then pops the menu (same as Finder / the file browser); it only selects, no expanding (owner decision, 2026-10-16).
        .overlay(RightClickMenu(onOpen: { highlightedRow = row.id }, items: { rowMenu(row) }))
        .onHover { hoveredRow = $0 ? row.id : (hoveredRow == row.id ? nil : hoveredRow) }
        .animation(IMuxMetric.hover, value: hovered)
        .accessibilityLabel(L10n.tr("Port \(String(row.port)), \(row.entry.listener.commandName), PID \(String(row.entry.listener.pid))", comment: "Port row, accessibility"))
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    /// The row's context menu (spec §3.4): copy address, PID, command line, directory (only after an expanded query), the command to end it.
    /// Usable without expanding; "Copy lsof command" and "Show program in Finder" had no users and were removed.
    private func rowMenu(_ row: PortListingModel.Row) -> [BlockMenuItem] {
        let pid = row.entry.listener.pid
        let detail = model.report?.port == row.port ? model.report?.entries.first { $0.listener.pid == pid } : nil
        let attribution = detail?.attribution ?? row.attribution
        return Self.rowMenuItems(.init(
            port: row.port, pid: pid, isOwnProcess: row.entry.listener.user == NSUserName(),
            commandLine: detail?.commandLine ?? row.commandLine, cwd: detail?.cwd,
            attribution: attribution, isDockerProxy: row.isDockerProxy,
            copy: copy,
            openInBrowser: { NSWorkspace.shared.open($0) },
            jump: model.onJump.map { jump in { jump(attribution) } },
            showInFinder: { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: $0)]) }))
    }

    struct RowMenuContext {
        var port: Int
        var pid: Int32
        var isOwnProcess: Bool
        var commandLine: String?
        var cwd: String?
        var attribution: PortAttribution
        var isDockerProxy: Bool
        var copy: (String) -> Void
        var openInBrowser: (URL) -> Void
        /// nil = cannot jump (`onJump` not wired).
        var jump: (() -> Void)?
        var showInFinder: (String) -> Void
    }

    /// Port row context menu, same design as the terminal area and the file browser (owner decision, 2026-10-26): grouped by category, each item with an icon.
    ///
    /// 1. Open: open `http://localhost:<port>` in a browser; when the service is in one of iMux's panes, "Go to pane".
    /// 2. Copy: address, PID, command line, directory.
    /// 3. The command that stops it (copy only, never executed for the user): Docker forwarding processes get `docker stop` (killing the forwarder is wrong), the rest get `kill`.
    /// 4. Show the directory in Finder (when the directory is known).
    static func rowMenuItems(_ c: RowMenuContext) -> [BlockMenuItem] {
        let address = "localhost:\(c.port)"
        var open = [BlockMenuItem(title: L10n.tr("Open in Browser", comment: "Port menu"), icon: "globe") {
            if let url = URL(string: "http://\(address)") { c.openInBrowser(url) }
        }]
        if case .pane = c.attribution, let jump = c.jump {
            open.append(BlockMenuItem(title: L10n.tr("Go to Pane", comment: "Port inspector button"),
                                      icon: "rectangle.split.2x1", action: jump))
        }
        var copies = [
            BlockMenuItem(title: L10n.tr("Copy Address localhost:\(String(c.port))", comment: "Port menu"), icon: "link") { c.copy(address) },
            BlockMenuItem(title: L10n.tr("Copy PID", comment: "Port menu"), icon: "number") { c.copy("\(c.pid)") },
        ]
        if let line = c.commandLine {
            copies.append(BlockMenuItem(title: L10n.tr("Copy Command Line", comment: "Port menu"), icon: "terminal") { c.copy(line) })
        }
        if let cwd = c.cwd {
            copies.append(BlockMenuItem(title: L10n.tr("Copy Folder", comment: "Port menu"), icon: "folder") { c.copy(cwd) })
        }
        let stop: BlockMenuItem
        if c.isDockerProxy {
            if case .docker(let container) = c.attribution {
                stop = BlockMenuItem(title: L10n.tr("Copy docker stop \(container.name)", comment: "Port menu"),
                                     icon: "shippingbox") { c.copy("docker stop \(container.name)") }
            } else {
                stop = BlockMenuItem(title: L10n.tr("Copy docker ps", comment: "Port menu"), icon: "shippingbox") { c.copy("docker ps") }
            }
        } else {
            let kill = c.isOwnProcess ? "kill \(c.pid)" : "sudo kill \(c.pid)"
            stop = BlockMenuItem(title: L10n.tr("Copy \(kill)", comment: "Session menu; argument is the session target"),
                                 icon: "xmark.octagon") { c.copy(kill) }
        }
        var groups = [open, copies, [stop]]
        if let cwd = c.cwd {
            var finder = FileCommands.showInFinder(cwd)
            finder.action = { c.showInFinder(cwd) }
            groups.append([finder])
        }
        return Array(groups.joined(separator: [BlockMenuItem.separator]))
    }

    /// The selected row and the detail below join into one card: the selected row rounds only its top two corners.
    private func rowCorners(selected: Bool) -> RectangleCornerRadii {
        let r = IMuxMetric.radiusRow
        return selected ? RectangleCornerRadii(topLeading: r, bottomLeading: 0, bottomTrailing: 0, topTrailing: r)
                        : RectangleCornerRadii(topLeading: r, bottomLeading: r, bottomTrailing: r, topTrailing: r)
    }

    private func disclosure(expanded: Bool, onAccent: Bool) -> some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(onAccent ? Color.white.opacity(0.85) : IMuxColor.fg3)
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .frame(width: 16, alignment: .leading)
    }

    /// Attribution column: a pane is written in the same style as the tmux status bar; the rest is neutral gray text.
    @ViewBuilder
    private func attribution(_ row: PortListingModel.Row, selected: Bool) -> some View {
        let (text, strong): (String, Bool) = switch row.attribution {
        case let .pane(_, name, _, index, paneID): (L10n.tr("\(name) · window \(index) · \(paneID)", comment: "Port owner"), true)
        case .otherTmuxServer: (L10n.tr("tmux (not in a current pane)", comment: "Port owner"), false)
        case .docker(let c): ("Docker · \(c.name)", false)
        case .dockerUnreachable: ("Docker", false)
        case .unattributed: (row.isDockerProxy ? "Docker" : "—", false)
        case .attributionUnavailable: (L10n.tr("Owner unknown", comment: "Port owner"), false)
        }
        HStack(spacing: 5) {
            if strong {
                Image(systemName: "rectangle.split.2x1")
                    .font(.system(size: 9))
                    .foregroundStyle(selected ? .white : IMuxColor.accent)
            }
            Text(text)
                .foregroundStyle(selected ? .white : (strong ? IMuxColor.fg : IMuxColor.fg3))
                .lineLimit(1).truncationMode(.middle)
        }
    }

    private func extraRow(_ port: Int) -> some View {
        VStack(spacing: 0) {
            Button { toggle(port) } label: {
                HStack(spacing: 0) {
                    disclosure(expanded: true, onAccent: true)
                    Text(verbatim: "\(port)")
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                        .frame(width: Column.port, alignment: .leading)
                    Text(L10n.tr("Not in the listening list", comment: "Port view"))
                        .foregroundStyle(Color.white.opacity(0.8))
                    Spacer(minLength: 0)
                }
                .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                .padding(.horizontal, 8)
                .frame(height: Column.rowHeight)
                .background(UnevenRoundedRectangle(cornerRadii: rowCorners(selected: true)).fill(IMuxColor.accent))
                .padding(.horizontal, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .imuxHandCursor()
            detail
        }
    }

    /// The expanded detail: attached below the selected row, same width, light accent background + border, joined with the selected row into one card.
    private var detail: some View {
        PortDetailView(model: model, lastMessage: $lastMessage, onCopied: showCopied)
            .padding(.leading, 16)
            .background(UnevenRoundedRectangle(cornerRadii: RectangleCornerRadii(
                topLeading: 0, bottomLeading: IMuxMetric.radiusRow,
                bottomTrailing: IMuxMetric.radiusRow, topTrailing: 0)).fill(IMuxColor.accentBg))
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
    }

    @ViewBuilder
    private var emptyState: some View {
        if listing.lastUpdated == nil, let failure = listing.lastFailure {
            message(L10n.tr("Check failed: \(failure)", comment: "Port view"))
        } else if listing.lastUpdated == nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).scaleEffect(0.7)
                Text(L10n.tr("Listing listening ports…", comment: "Port view"))
            }
            .font(IMuxMetric.ui(IMuxMetric.fontSmall))
            .foregroundStyle(IMuxColor.fg2)
            .padding(.vertical, 28)
        } else if listing.rows.isEmpty {
            message(L10n.tr("No TCP ports are listening", comment: "Port view"))
        } else if visibleRows.isEmpty, extraPort == nil {
            message(Int(query).map { _ in L10n.tr("No matching ports. Press Return to check \(query) alone.", comment: "Port view") }
                    ?? L10n.tr("No matching ports or processes", comment: "Port view"))
        }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(IMuxMetric.ui(IMuxMetric.fontSmall))
            .foregroundStyle(IMuxColor.fg3)
            .padding(.vertical, 28)
    }

    private func toggle(_ port: Int) {
        model.openPanel(port: model.selectedPort == port ? nil : port)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showCopied()
    }

    struct CopiedBubble: Equatable {
        let id = UUID()
        let point: CGPoint
    }

    /// Pop up "Copied" above the current mouse position. The position is the mouse coordinate in the window (AppKit lower-left origin) converted to this view's coordinates.
    private func showCopied() {
        guard let window = NSApp.keyWindow, let content = window.contentView else { return }
        let mouse = window.mouseLocationOutsideOfEventStream
        let point = CGPoint(x: mouse.x - viewOrigin.x, y: content.bounds.height - mouse.y - viewOrigin.y)
        let bubble = CopiedBubble(point: point)
        copied = bubble
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            if copied == bubble { copied = nil }
        }
    }

    @ViewBuilder
    private var copiedBubble: some View {
        if let copied {
            Text(L10n.tr("Copied", comment: "Copy bubble"))
                .font(IMuxMetric.ui(IMuxMetric.fontSmall, .medium))
                .foregroundStyle(IMuxColor.fg)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(IMuxColor.menuBg))
                .overlay(Capsule().strokeBorder(IMuxColor.menuBorder, lineWidth: 1))
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                .fixedSize()
                .position(x: copied.point.x, y: copied.point.y - 18)
                .transition(.opacity)
                .allowsHitTesting(false)
                .accessibilityLabel(L10n.tr("Copied", comment: "Copy bubble"))
        }
    }
}
