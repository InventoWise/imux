import AppKit
import CommandBook
import SwiftUI

// The table part of the Runbook: column widths, column headers, command rows (spec 2026-10-22-imux-runbook-scopes-design §3.2). The shell is the same as the ports view
// (selected = solid accent, hover light background, the expanded row joined with the detail below into one card). The row start has only the status dot, the main text is the display name (`CommandNaming`),
// the directory is demoted to a "Project" column -- the earlier directory grouping, disclosure arrow and pin prefix made it hard to tell whether a row was a command or a directory (owner decision, 2026-10-22).

/// Which columns fit (pure function, testable). The name column keeps at least ~200pt; when space runs out they are hidden in the order "Runs -> Recent -> Project",
/// and the hidden information is still in the expanded detail. The status column is always there: it decides what a click will do.
struct RunbookColumns: Equatable {
    var project: Bool
    var lastRun: Bool
    var runs: Bool

    static func fitting(width: CGFloat) -> RunbookColumns {
        RunbookColumns(project: width >= 640, lastRun: width >= 740, runs: width >= 820)
    }

    /// Row outer margin 6 + inner padding 8; status dot 18.
    static let outer: CGFloat = 6
    static let inner: CGFloat = 8
    static let status: CGFloat = 18
    static let projectWidth: CGFloat = 156
    static let stateWidth: CGFloat = 168
    static let lastRunWidth: CGFloat = 84
    static let runsWidth: CGFloat = 56
    static let actionsWidth: CGFloat = 52
    static let rowHeight: CGFloat = 30
    /// Start of the name column (the "Name" column header aligns with it).
    static let nameStart: CGFloat = outer + inner + status
}

// MARK: - Column headers

/// Column headers of the flat table (project cards have none): Name, Project, Recent and Runs can be clicked to sort, same style as the ports view and file browser
/// (`SortHeaderCell`) -- click again to reverse, the third click returns to the scope's default order.
struct RunbookColumnHeader: View {
    let columns: RunbookColumns
    let sortKey: RunbookLayout.SortKey?
    let ascending: Bool
    let onSort: (RunbookLayout.SortKey) -> Void

    var body: some View {
        HStack(spacing: 0) {
            sort(L10n.tr("Name", comment: "Runbook column"), .name, alignment: .leading,
                 insets: EdgeInsets(top: 0, leading: RunbookColumns.nameStart, bottom: 0, trailing: 4), divider: false)
                .frame(maxWidth: .infinity)
            if columns.project {
                sort(L10n.tr("Folder", comment: "Runbook column"), .project).frame(width: RunbookColumns.projectWidth)
            }
            Text(L10n.tr("Status", comment: "Runbook column"))
                .padding(.leading, 8)
                .frame(width: RunbookColumns.stateWidth, alignment: .leading)
                .overlay(alignment: .leading) { Rectangle().fill(IMuxColor.sep).frame(width: 1, height: 12) }
            if columns.lastRun { sort(L10n.tr("Last Seen", comment: "Runbook column"), .lastSeen).frame(width: RunbookColumns.lastRunWidth) }
            if columns.runs {
                sort(L10n.tr("Runs", comment: "Runbook column"), .runs, alignment: .trailing,
                     insets: EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 8)).frame(width: RunbookColumns.runsWidth)
            }
            Color.clear.frame(width: RunbookColumns.actionsWidth + RunbookColumns.inner + RunbookColumns.outer)
        }
        .font(IMuxMetric.ui(IMuxMetric.fontMicro, .medium))
        .foregroundStyle(IMuxColor.fg3)
        .frame(height: 24)
        .overlay(alignment: .bottom) { IMuxSeparator(.horizontal) }
    }

    private func sort(_ title: String, _ key: RunbookLayout.SortKey, alignment: Alignment = .leading,
                      insets: EdgeInsets = EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 4),
                      divider: Bool = true) -> some View {
        SortHeaderCell(title: title, active: sortKey == key, ascending: ascending, alignment: alignment,
                       insets: insets, divider: divider) { onSort(key) }
    }
}

/// One sentence when a card has no rows, left edge aligned with the name column.
struct RunbookNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(IMuxMetric.ui(IMuxMetric.fontSmall))
            .foregroundStyle(IMuxColor.fg3)
            .padding(.leading, RunbookColumns.nameStart)
            .padding(.trailing, 16)
            .frame(maxWidth: .infinity, minHeight: RunbookColumns.rowHeight, alignment: .leading)
    }
}

// MARK: - Command rows

/// One command per row. A click selects and expands / collapses the detail, a double click does the primary action (run / switch over / complete), and right-click and the row-end ⋯ share one menu
/// (`CommandRowMenu`). The primary action button and ⋯ appear on hover or selection; on the keyboard ↑↓ selects and ↩ does the primary action (`RunbookView`).
struct RunbookTableRow: View {
    let row: CommandCatalog.Row
    let columns: RunbookColumns
    let isSelected: Bool
    let isExpanded: Bool
    let isHovered: Bool
    /// The project card it is in: the menu gets one more item "Remove from "name"".
    var goal: (id: UUID, name: String)? = nil
    let coordinator: CommandBookCoordinator
    let onSelect: () -> Void
    let onHover: (Bool) -> Void

    var body: some View {
        HStack(spacing: 0) {
            RunbookStatusGlyph(status: row.status, onAccent: isSelected)
                .frame(width: RunbookColumns.status, alignment: .leading)
            nameCell
                .frame(maxWidth: .infinity, alignment: .leading)
            if columns.project {
                Text(verbatim: row.project)
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.85) : IMuxColor.fg2)
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.leading, 8).padding(.trailing, 8)
                    .frame(width: RunbookColumns.projectWidth, alignment: .leading)
                    .help(RunbookText.folder(row.entry.cwd, home: NSHomeDirectory()))
            }
            RunbookStateCell(status: row.status, onAccent: isSelected)
                .padding(.leading, 8)
                .frame(width: RunbookColumns.stateWidth, alignment: .leading)
            if columns.lastRun {
                Text(RunbookText.lastSeen(row.entry, now: coordinator.now()))
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                    .foregroundStyle(secondary)
                    .lineLimit(1)
                    .padding(.leading, 8)
                    .frame(width: RunbookColumns.lastRunWidth, alignment: .leading)
            }
            if columns.runs {
                Text(verbatim: row.entry.runCount > 0 ? String(row.entry.runCount) : "—")
                    .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                    .monospacedDigit()
                    .foregroundStyle(secondary)
                    .padding(.trailing, 8)
                    .frame(width: RunbookColumns.runsWidth, alignment: .trailing)
            }
            // The action column must always hold its space: when not hovered `actions` is empty, and a `frame` on an empty view takes no room, so the columns to the right of the row shift right
            // and no longer line up with the header (measured offscreen: shifted 52pt).
            Color.clear
                .frame(width: RunbookColumns.actionsWidth, height: 1)
                .overlay(alignment: .trailing) { actions }
        }
        .padding(.horizontal, RunbookColumns.inner)
        .frame(height: RunbookColumns.rowHeight)
        .background(UnevenRoundedRectangle(cornerRadii: RunbookShape.rowCorners(expanded: isExpanded))
            .fill(isSelected ? IMuxColor.accent : (isExpanded ? IMuxColor.accentBg : (isHovered ? IMuxColor.sel : .clear))))
        .padding(.horizontal, RunbookColumns.outer)
        .contentShape(Rectangle())
        .imuxHandCursor()
        .onTapGesture {
            // Double click: the first click already selected and expanded, the second only does the primary action and does not collapse again (Finder: click selects, double click opens).
            if NSApp.currentEvent?.clickCount ?? 1 >= 2 { perform() } else { onSelect() }
        }
        .onHover(perform: onHover)
        .animation(IMuxMetric.hover, value: isHovered)
        .contextMenu { CommandRowMenu(row: row, coordinator: coordinator, goal: goal) }
        .help(QuickLaunchRow.helpText(row))   // the raw command appears only here and in the detail
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.displayName + L10n.tr(", ", comment: "Separator between file names in a list")
                            + QuickLaunchRow.accessibilityText(row))
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction(named: row.action.footerLabel) { perform() }
        .accessibilityAction(named: L10n.tr("Edit", comment: "Accessibility action")) { coordinator.presentEditor(entryID: row.id) }
        .accessibilityAction(named: row.isPinned ? L10n.tr("Unpin", comment: "Command action") : L10n.tr("Pin", comment: "Command action")) { coordinator.togglePin(row.id) }
        .accessibilityAction(named: L10n.tr("Hide", comment: "Command action")) { coordinator.hide(row.id) }
    }

    private var secondary: Color { isSelected ? Color.white.opacity(0.8) : IMuxColor.fg3 }

    /// Display name; pinned ones are followed by a small gray pin (the row start keeps only the status dot).
    private var nameCell: some View {
        HStack(spacing: 5) {
            Text(verbatim: row.displayName)
                .font(IMuxMetric.ui(IMuxMetric.fontEntry, .medium))
                .foregroundStyle(isSelected ? .white : IMuxColor.fg)
                .lineLimit(1).truncationMode(.tail)
            if row.isPinned {
                Image(systemName: IMuxIcon.pin)
                    .font(.system(size: 8))
                    .foregroundStyle(secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.trailing, 10)
    }

    @ViewBuilder
    private var actions: some View {
        if isHovered || isSelected {
            HStack(spacing: 2) {
                IMuxIconButton(row.action.symbol, label: row.action.footerLabel, size: 11,
                               color: isSelected ? .white : IMuxColor.accent) { perform() }
                Menu { CommandRowMenu(row: row, coordinator: coordinator, goal: goal) } label: {
                    Image(systemName: IMuxIcon.more)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .tint(isSelected ? .white : IMuxColor.fg2)
                .accessibilityLabel(L10n.tr("More Actions", comment: "Block title bar menu"))
            }
            .transition(.opacity)
        }
    }

    private func perform() {
        Task { await coordinator.perform(row.action, entryID: row.id) }
    }
}

/// Status column: where a running one runs (session:window or terminal name), needs-completion is amber, idle is a gray "Not running".
/// Shape (the status dot on the left) + text + color all say it together, not color alone.
struct RunbookStateCell: View {
    let status: CommandCatalog.Status
    var onAccent = false

    var body: some View {
        HStack(spacing: 5) {
            Text(RunbookText.state(status))
                .foregroundStyle(onAccent ? .white : tint)
                .lineLimit(1)
                .layoutPriority(1)
            if case .runningInTmux(let session, let window) = status {
                Text(verbatim: window.map { "\(session):\($0)" } ?? session)
                    .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                    .foregroundStyle(onAccent ? Color.white.opacity(0.8) : IMuxColor.fg3)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .font(IMuxMetric.ui(IMuxMetric.fontSmall))
        .padding(.trailing, 8)
    }

    private var tint: Color {
        switch status {
        case .runningInTmux, .runningExternally: IMuxColor.running
        case .needsCompletion: IMuxColor.warn
        case .idle: IMuxColor.fg3
        }
    }
}

enum RunbookShape {
    /// The expanded row rounds only its top two corners, joined with the detail below into one card (same as the ports view).
    static func rowCorners(expanded: Bool) -> RectangleCornerRadii {
        let r = IMuxMetric.radiusRow
        return expanded ? RectangleCornerRadii(topLeading: r, bottomLeading: 0, bottomTrailing: 0, topTrailing: r)
                        : RectangleCornerRadii(topLeading: r, bottomLeading: r, bottomTrailing: r, topTrailing: r)
    }

    static let detailCorners = RectangleCornerRadii(topLeading: 0, bottomLeading: IMuxMetric.radiusRow,
                                                    bottomTrailing: IMuxMetric.radiusRow, topTrailing: 0)
}

extension RunbookText {
    /// Text of the status column. Where it runs is a separate cell (monospaced); this says only the status itself.
    static func state(_ status: CommandCatalog.Status) -> String {
        switch status {
        case .runningInTmux: L10n.tr("Running", comment: "Command status")
        case .runningExternally(let terminal):
            terminal.map { name in L10n.tr("Running in \(name)", comment: "Command status; argument is a terminal app") }
                ?? L10n.tr("Running in another terminal", comment: "Command status")
        case .needsCompletion: L10n.tr("Needs completing", comment: "Command status: has redacted parts to fill in")
        case .idle: L10n.tr("Not running", comment: "Command status")
        }
    }

    /// "Recent" column: when it was last seen running; manually added ones that never ran show "—".
    static func lastSeen(_ entry: CommandEntry, now: Date) -> String {
        entry.runCount == 0 && entry.lastRun == nil ? "—" : relative(entry.lastSeenAt, now: now)
    }

    /// Directory: the home directory is written as `~`.
    static func folder(_ path: String, home: String) -> String {
        path == home ? "~" : (path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path)
    }
}
