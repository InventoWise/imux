import AppKit
import CommandBook
import SwiftUI

/// The expanded row (spec 2026-10-22-imux-runbook-main-view-design §4): attached below the selected row, light accent background,
/// joined with the selected row into one card (same as the ports view's `PortDetailView`).
///
/// A few key-value rows: note (if any) / directory / command / record / project; one row of actions -- the primary action is the only accent-colored button.
/// "Hide this one" does not live permanently here (owner decision, 2026-10-22): the "Frequent" scope already keeps one-off commands out, and hiding is low-frequency cleanup,
/// kept in "More", the context menu and the row-end ⋯ (the same `CommandRowMenu`).
/// Formerly a separate block on top with a background and border for the command, and below it another "Status" row: the status is already in the table row, the command folds into the key-values,
/// and one click copies the whole thing (`CopyableText`, owner decision, 2026-10-22).
struct RunbookDetailView: View {
    let row: CommandCatalog.Row
    let coordinator: CommandBookCoordinator
    var goal: (id: UUID, name: String)? = nil

    var body: some View {
        let document = coordinator.store.document
        let groups = document.projects.filter { $0.items.contains { $0.entryID == row.id } }.map(\.name)
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 7) {
                // The note is written by the user and goes in the first row: usually "the one thing to know before running".
                if let note = row.entry.note {
                    GridRow {
                        label(L10n.tr("Notes", comment: "Command editor field"))
                        Text(verbatim: note)
                            .font(IMuxMetric.ui(IMuxMetric.fontBody))
                            .foregroundStyle(IMuxColor.fg)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                GridRow {
                    label(L10n.tr("Folder", comment: "Runbook column"))
                    HStack(spacing: 6) {
                        // Show the `~` abbreviation, but copy the absolute path: pasted elsewhere (scripts, instructions for another machine) it does not depend on `~` expansion.
                        CopyableText(RunbookText.folder(row.entry.cwd, home: NSHomeDirectory()), payload: row.entry.cwd,
                                     pinsLastPathComponent: true)
                            .padding(.leading, -6)
                            .layoutPriority(1)
                        CopyLink(L10n.tr("Copy cd Command", comment: "Runbook detail"),
                                 payload: RunbookText.cdCommand(row.entry.cwd), symbol: "terminal") { _ in }
                            .help(RunbookText.cdCommand(row.entry.cwd))
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.entry.cwd)])
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: IMuxIcon.folder).font(.system(size: 10))
                                Text(L10n.tr("Show in Finder", comment: "Runbook detail"))
                            }
                        }
                        .imuxButton(.cancel)
                    }
                }
                GridRow {
                    label(L10n.tr("Command", comment: "Command editor field"))
                    CopyableText(row.entry.command, maxLines: nil)
                        .padding(.leading, -6)
                }
                GridRow {
                    label(L10n.tr("History", comment: "Runbook detail"))
                    Text(RunbookText.history(row.entry, now: coordinator.now()))
                        .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                        .foregroundStyle(IMuxColor.fg2)
                }
                if !groups.isEmpty {
                    GridRow {
                        label(L10n.tr("Projects", comment: "Runbook detail"))
                        HStack(spacing: 5) {
                            ForEach(groups, id: \.self) { chip($0) }
                        }
                    }
                }
            }
            actionBar
        }
        .padding(.leading, RunbookColumns.status + RunbookColumns.inner)
        .padding(.trailing, 14)
        .padding(.top, 10).padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(UnevenRoundedRectangle(cornerRadii: RunbookShape.detailCorners).fill(IMuxColor.accentBg))
        .padding(.horizontal, RunbookColumns.outer)
        .padding(.bottom, 6)
    }

    private var actionBar: some View {
        HStack(spacing: 8) {
            Button { perform() } label: {
                Label(Self.primaryTitle(row.action), systemImage: row.action.symbol)
            }
            .imuxButton(.accent)
            Button(L10n.tr("Edit…", comment: "Menu item")) { coordinator.presentEditor(entryID: row.id) }
                .imuxButton(.plain)
            Button(row.isPinned ? L10n.tr("Unpin", comment: "Command action") : L10n.tr("Pin", comment: "Command action")) {
                coordinator.togglePin(row.id)
            }
            .imuxButton(.plain)
            // The menu uses the same button style too (with a hover state); the old borderless menu gave no feedback on hover.
            Menu {
                CommandRowMenu(row: row, coordinator: coordinator, goal: goal)
            } label: {
                HStack(spacing: 3) {
                    Text(L10n.tr("More", comment: "Runbook detail menu"))
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .imuxButton(.plain)
            .fixedSize()
        }
    }

    static func primaryTitle(_ action: CommandCatalog.PrimaryAction) -> String {
        switch action {
        case .run: L10n.tr("Run", comment: "Command menu")
        case .switchTo: L10n.tr("Switch to It", comment: "Command menu")
        case .showWhere: L10n.tr("Show where it runs", comment: "Quick launch footer action")
        case .complete: L10n.tr("Complete and Run…", comment: "Command menu")
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(IMuxMetric.ui(IMuxMetric.fontSmall))
            .foregroundStyle(IMuxColor.fg3)
            .gridColumnAlignment(.trailing)
    }

    private func chip(_ name: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: IMuxIcon.project).font(.system(size: 9))
            Text(verbatim: name).lineLimit(1)
        }
        .font(IMuxMetric.ui(IMuxMetric.fontSmall))
        .foregroundStyle(IMuxColor.fg2)
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(Capsule().fill(IMuxColor.btn))
        .overlay(Capsule().strokeBorder(IMuxColor.sep, lineWidth: 1))
    }

    private func perform() {
        Task { await coordinator.perform(row.action, entryID: row.id) }
    }
}

extension RunbookText {
    /// Content of "Copy cd command": written as is when the path contains only safe characters, otherwise wrapped in single quotes (an inner `'` is written as `'\\''`).
    static func cdCommand(_ path: String) -> String {
        let safe = path.allSatisfy { $0.isLetter || $0.isNumber || "/._-+@%:,~".contains($0) }
        guard !safe else { return "cd \(path)" }
        return "cd '" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// "First recorded Oct 12 · run 14 times · last 3 hours ago"; manually added ones never run say "Never run".
    static func history(_ entry: CommandEntry, now: Date) -> String {
        let first = L10n.tr("First recorded \(entry.firstSeenAt.formatted(date: .abbreviated, time: .omitted))", comment: "Runbook detail history")
        guard entry.runCount > 0 || entry.lastRun != nil else {
            return first + " · " + L10n.tr("Never run", comment: "Quick launch tooltip")
        }
        return [first,
                L10n.tr("Ran \(entry.runCount) times", comment: "Runbook detail history"),
                L10n.tr("Last seen \(relative(entry.lastSeenAt, now: now))", comment: "Runbook detail history; argument is a relative time")]
            .joined(separator: " · ")
    }
}
