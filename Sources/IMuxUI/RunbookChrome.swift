import CommandBook
import SwiftUI

// The Runbook's scope control, auto-backup notice bar and project cards (spec 2026-10-22-imux-runbook-scopes-design §3).

/// Three scopes, matching the three things the Runbook does: bring up a batch (Projects), find one again (Frequent), everything is here (All).
public enum RunbookScope: String, CaseIterable, Sendable {
    case projects
    case frequent
    case all

    var title: String {
        switch self {
        case .projects: L10n.tr("Projects", comment: "Runbook detail")
        case .frequent: L10n.tr("Frequent", comment: "Runbook scope")
        case .all: L10n.tr("All", comment: "Runbook scope")
        }
    }

    var help: String {
        switch self {
        case .projects: L10n.tr("Commands you start together", comment: "Runbook scope help")
        case .frequent: L10n.tr("Pinned, running, added by hand, or run more than once", comment: "Runbook scope help")
        case .all: L10n.tr("Everything recorded, including one-off commands", comment: "Runbook scope help")
        }
    }
}

// MARK: - Scope segmented control

/// Segmented control, same style as the old sidebar's "Sessions / Runbook" segmented bar: in a slightly lighter groove, the selected segment is a raised rounded block.
/// Each segment carries a count: you know how many are over there without clicking in.
struct RunbookScopePicker: View {
    let selection: RunbookScope
    let counts: [RunbookScope: Int]
    let onSelect: (RunbookScope) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(RunbookScope.allCases, id: \.self) { segment($0) }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(IMuxColor.sel))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.tr("Runbook scope", comment: "Runbook scope, accessibility"))
    }

    private func segment(_ scope: RunbookScope) -> some View {
        let selected = scope == selection
        return Button { onSelect(scope) } label: {
            HStack(spacing: 5) {
                Text(scope.title)
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall, selected ? .semibold : .regular))
                    .foregroundStyle(selected ? IMuxColor.fg : IMuxColor.fg2)
                Text(verbatim: String(counts[scope] ?? 0))
                    .font(IMuxMetric.ui(IMuxMetric.fontMeta))
                    .monospacedDigit()
                    .foregroundStyle(IMuxColor.fg3)
            }
            .padding(.horizontal, 10)
            .frame(height: 20)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(IMuxColor.btn)
                        .shadow(color: .black.opacity(0.12), radius: 1, y: 0.5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        .help(scope.help)
        .accessibilityLabel("\(scope.title), \(counts[scope] ?? 0)")
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }
}

// MARK: - Auto-backup notice bar

/// Auto-backup stores sessions, not commands, and does not go into the command table (§3.4): when there are restorable sessions, one line is shown under the toolbar.
struct RunbookRestoreBanner: View {
    let count: Int
    let onRestore: () -> Void
    let onDismiss: () -> Void
    let onClear: () -> Void

    /// Whether it should appear: there is something restorable and it is not the batch the user dismissed (pure function, testable).
    static func shows(restorable: Set<String>, dismissed: Set<String>?) -> Bool {
        !restorable.isEmpty && restorable != dismissed
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: IMuxIcon.autoBackup)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(IMuxColor.accent)
                .accessibilityHidden(true)
            Text(L10n.tr("\(count) sessions can be restored from Auto Backup", comment: "Runbook restore banner"))
                .font(IMuxMetric.ui(IMuxMetric.fontBody))
                .foregroundStyle(IMuxColor.fg)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button(L10n.tr("Review and Restore…", comment: "Runbook restore banner"), action: onRestore)
                .imuxButton(.accent)
            IMuxIconButton(IMuxIcon.close, label: L10n.tr("Dismiss", comment: "Runbook restore banner"), size: 10,
                           color: IMuxColor.fg3, action: onDismiss)
        }
        .padding(.leading, 14).padding(.trailing, 10)
        .frame(height: 38)
        .background(IMuxColor.cardOn)
        .overlay(alignment: .bottom) { IMuxSeparator(.horizontal) }
        .help(L10n.tr("tmux sessions are saved here automatically, so you can restore them after the tmux server is gone.", comment: "Runbook auto backup help"))
        .contextMenu {
            Button(action: onRestore) { Label(L10n.tr("Restore Sessions…", comment: "Runbook auto backup menu"), systemImage: "clock.arrow.circlepath") }
            Divider()
            Button(action: onClear) { Label(L10n.tr("Clear Auto Backup", comment: "Runbook auto backup menu"), systemImage: "trash") }
        }
    }
}

// MARK: - Project cards

/// One card per project (§3.3): the card head has the name, count and running count, "Start All" (the only accent color on the card) and ⋯;
/// the rows inside the card use the same component as the flat table.
struct RunbookProjectCard<Rows: View>: View {
    let group: RunbookLayout.Group
    let projectID: UUID
    let coordinator: CommandBookCoordinator
    @ViewBuilder var rows: () -> Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            IMuxSeparator(.horizontal)
            VStack(spacing: 0) {
                if group.rows.isEmpty {
                    RunbookNote(text: L10n.tr("No commands yet. Right-click a command and choose Add to Project.", comment: "Empty project"))
                }
                rows()
            }
            .padding(.vertical, 4)
        }
        .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusCard).fill(IMuxColor.bgBlock))
        .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusCard).strokeBorder(IMuxColor.blockBorder, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: IMuxMetric.radiusCard))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: IMuxIcon.project)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(IMuxColor.fg2)
                .accessibilityHidden(true)
            Text(verbatim: group.title)
                .font(IMuxMetric.ui(IMuxMetric.fontRow, .semibold))
                .foregroundStyle(IMuxColor.fg)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Text(RunbookView.projectSummary(group))
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                .foregroundStyle(IMuxColor.fg3)
                .lineLimit(1)
            Spacer(minLength: 8)
            if group.idleCount > 0 {
                RunbookLaunchButton(action: { coordinator.presentProjectLaunch(projectID: projectID) })
            }
            RunbookMenuButton(symbol: IMuxIcon.more, label: L10n.tr("More Actions", comment: "Block title bar menu"),
                              items: menuItems)
        }
        .padding(.leading, 14).padding(.trailing, 8)
        .frame(height: 40)
        .background(IMuxColor.head)
        .contentShape(Rectangle())
        .contextMenu {
            // The same items as ⋯ (`menuItems`), with the same icons.
            BlockMenuContent(items: menuItems())
        }
    }

    private func menuItems() -> [BlockMenuItem] {
        [BlockMenuItem(title: L10n.tr("Start All…", comment: "Project menu"), enabled: group.idleCount > 0, icon: "play") {
            coordinator.presentProjectLaunch(projectID: projectID)
         },
         BlockMenuItem(title: L10n.tr("Edit…", comment: "Menu item"), icon: "square.and.pencil") { coordinator.presentProjectEditor(projectID: projectID) },
         .separator,
         BlockMenuItem(title: L10n.tr("Delete Project", comment: "Project menu"), icon: "trash") { coordinator.deleteProject(projectID) }]
    }
}
