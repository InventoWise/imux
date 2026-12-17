import SwiftUI

/// The version row of Settings "About iMux": progress and results of checking, downloading and installing all show in this row, with no dialog
/// (a dialog would appear on another screen with multiple displays; owner decision, 2026-10-18).
struct AppUpdateRow: View {
    let versionText: String
    let updates: AppUpdates

    var body: some View {
        // The version number follows the title, the status icon goes before the sentence it explains, and only buttons go on the right (owner decision, 2026-10-18).
        var row = SettingsRow("iMux", titleSuffix: versionText,
                              detail: AppUpdateRowText.detail(updates.phase, lastCheck: updates.lastCheck)) {
            HStack(spacing: 10) { actions }
        }
        row.detailIcon = AnyView(status)
        return row
    }

    @ViewBuilder private var status: some View {
        switch updates.phase {
        case .checking, .preparing, .installing:
            ProgressView().controlSize(.mini)
        case .downloading(_, let fraction):
            if let fraction {
                ProgressView(value: fraction).progressViewStyle(.circular).controlSize(.mini)
            } else {
                ProgressView().controlSize(.mini)
            }
        case .upToDate:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
        case .available, .readyToInstall:
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
        case .idle:
            EmptyView()
        }
    }

    @ViewBuilder private var actions: some View {
        switch updates.phase {
        case .idle, .upToDate, .failed:
            Button(L10n.tr("Check for Updates", comment: "About page button")) { updates.checkNow() }
                .buttonStyle(.bordered)
                .disabled(!updates.canCheck)
                .imuxHandCursor(updates.canCheck)
        case .checking, .downloading:
            Button(L10n.tr("Cancel", comment: "Sheet button")) { updates.respond(.cancel) }
                .buttonStyle(.bordered)
                .imuxHandCursor()
        case .available, .readyToInstall:
            Button(L10n.tr("Later", comment: "About page button")) { updates.respond(.later) }
                .buttonStyle(.bordered)
                .imuxHandCursor()
            Button(L10n.tr("Install and Relaunch", comment: "About page button")) { updates.respond(.install) }
                .buttonStyle(.borderedProminent)
                .imuxHandCursor()
        case .preparing, .installing:
            EmptyView()
        }
    }
}

/// The explanation line under the version row. A pure function; tests check it directly.
enum AppUpdateRowText {
    static func detail(_ phase: AppUpdatePhase, lastCheck: Date?) -> String {
        switch phase {
        case .idle:
            return lastCheckText(lastCheck)
        case .checking:
            return L10n.tr("Checking for a new version of iMux…", comment: "About page update status")
        case .upToDate:
            return L10n.tr("iMux is up to date.", comment: "About page update status") + " " + lastCheckText(lastCheck)
        case .available(let version):
            return L10n.tr("iMux \(version) is available. Sessions keep running in tmux while iMux relaunches.",
                           comment: "About page update status")
        case .downloading(let version, let fraction):
            if let fraction {
                let percent = String(Int(fraction * 100))
                return L10n.tr("Downloading iMux \(version)… \(percent)%", comment: "About page update status")
            }
            return L10n.tr("Downloading iMux \(version)…", comment: "About page update status")
        case .preparing(let version):
            return L10n.tr("Preparing iMux \(version)…", comment: "About page update status")
        case .readyToInstall(let version):
            return L10n.tr("iMux \(version) is downloaded. Relaunch to finish; sessions keep running in tmux.",
                           comment: "About page update status")
        case .installing(let version):
            return L10n.tr("Installing iMux \(version). iMux will relaunch…", comment: "About page update status")
        case .failed(let message):
            return L10n.tr("Couldn't update iMux: \(message)", comment: "About page update status")
        }
    }

    static func lastCheckText(_ last: Date?) -> String {
        guard let last else { return L10n.tr("Not checked yet.", comment: "About page") }
        let time = last.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(L10n.language))
        return L10n.tr("Last checked: \(time)", comment: "About page")
    }
}
