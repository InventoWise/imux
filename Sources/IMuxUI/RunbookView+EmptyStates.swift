import CommandBook
import SwiftUI

/// Empty states of the Runbook: each kind of "nothing" says what it is and gives a next step (command-book spec §8.5, scopes spec §3.1).
extension RunbookView {
    @ViewBuilder
    func flatEmpty(isResults: Bool, document: CommandBookDocument) -> some View {
        if isResults {
            noMatch
            Spacer(minLength: 0)
        } else if coordinator.runbookScope == .frequent, document.entries.contains(where: { !document.isHidden($0.id) }) {
            emptyMessage(symbol: IMuxIcon.pin, title: L10n.tr("No frequent commands yet", comment: "Runbook empty scope"),
                         text: L10n.tr("Commands you pin, add by hand, run more than once, or that are running now show up here.", comment: "Runbook empty scope")) {
                Button(L10n.tr("Show All", comment: "Runbook empty scope")) { coordinator.runbookScope = .all }
                    .imuxButton(.plain)
            }
        } else {
            emptyState
        }
    }

    /// The "Projects" scope is empty: explain what a project is and give two ways forward (command-book spec §7.2).
    var projectsEmpty: some View {
        emptyMessage(symbol: IMuxIcon.project, title: L10n.tr("No projects yet", comment: "Runbook empty scope"),
                     text: L10n.tr("A project keeps commands you start together, like a server, its tunnel and its worker, so you can start them all at once.", comment: "Runbook empty scope")) {
            Button(L10n.tr("New Project…", comment: "Command panel menu; a project groups commands")) { coordinator.presentNewProject(items: []) }
                .imuxButton(.accent)
            Button(L10n.tr("Save Running Commands as Project…", comment: "Command panel menu")) { coordinator.presentSaveRunningAsProject() }
                .imuxButton(.plain)
                .disabled(!coordinator.isMenuActionAvailable(.saveRunningAsProject))
        }
    }

    func emptyMessage(symbol: String, title: String, text: String,
                              @ViewBuilder actions: () -> some View) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 20))
                .foregroundStyle(IMuxColor.fg3)
                .frame(width: 44, height: 44)
                .background(RoundedRectangle(cornerRadius: 10).fill(IMuxColor.iconTile))
            Text(title)
                .font(IMuxMetric.ui(14, .semibold))
                .foregroundStyle(IMuxColor.fg)
            Text(text)
                .font(IMuxMetric.ui(IMuxMetric.fontBody))
                .foregroundStyle(IMuxColor.fg2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            HStack(spacing: 8) { actions() }.padding(.top, 4)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Give a next step when there is not a single command (command-book spec §8.5).
    var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: IMuxIcon.commandBook)
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(IMuxColor.accent)
                .frame(width: 52, height: 52)
                .background(RoundedRectangle(cornerRadius: 12).fill(IMuxColor.accentBg))
            Text(L10n.tr("No commands yet", comment: "Command panel empty state"))
                .font(IMuxMetric.ui(15, .semibold))
                .foregroundStyle(IMuxColor.fg)
            Text(L10n.tr("Commands that run in iMux for more than 30 seconds are recorded here automatically, grouped by folder.", comment: "Command panel empty state"))
                .font(IMuxMetric.ui(IMuxMetric.fontBody))
                .foregroundStyle(IMuxColor.fg2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            HStack(spacing: 8) {
                Button(L10n.tr("Add Command…", comment: "Command panel menu")) { coordinator.presentAdd() }
                    .imuxButton(.accent)
                Button(L10n.tr("New Project…", comment: "Command panel menu; a project groups commands")) { coordinator.presentNewProject(items: []) }
                    .imuxButton(.plain)
            }
            .padding(.top, 4)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var noMatch: some View {
        VStack(spacing: 8) {
            Text(L10n.tr("No commands match “\(model.trimmedQuery)”", comment: "Command panel search"))
                .font(IMuxMetric.ui(IMuxMetric.fontBody))
                .foregroundStyle(IMuxColor.fg2)
            Button(L10n.tr("Add “\(model.trimmedQuery)” as a Command…", comment: "Command panel search")) { coordinator.presentAdd(prefill: model.trimmedQuery) }
                .imuxButton(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}
