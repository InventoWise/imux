import SwiftUI

/// The tmux and tmux server rows in "About iMux". When tmux was installed by Homebrew and has a new version, "Upgrade tmux" is offered;
/// when the server is older than the tmux on disk, "Restart tmux server…" is offered: it first lists the sessions and programs that will be ended and then confirms
/// (`RestartServerSheet`, the same one as the version mismatch page), and after confirmation commands are restored together per the auto backup (owner decision, 2026-10-22).
struct TmuxVersionRows: View {
    let info: SettingsAboutInfo
    let upgrade: TmuxUpgrade?
    @State private var restartPlan: ServerRestartPlan?

    var body: some View {
        var tmux = SettingsRow("tmux", titleSuffix: upgrade?.clientVersion ?? info.tmuxVersion,
                               detail: TmuxUpgradeText.tmuxDetail(path: info.tmuxPath, upgrade: upgrade)) {
            if let upgrade, upgrade.brewStatus?.canUpgrade == true || upgrade.state == .running {
                Button(L10n.tr("Upgrade tmux", comment: "tmux setup page button")) {
                    Task { await upgrade.upgrade() }
                }
                .buttonStyle(.bordered)
                .disabled(upgrade.state == .running)
                .imuxHandCursor(upgrade.state != .running)
            }
        }
        tmux.detailIcon = AnyView(icon)
        var server = SettingsRow("tmux server", titleSuffix: upgrade?.serverVersion,
                                 detail: TmuxUpgradeText.serverDetail(upgrade: upgrade),
                                 showsSeparator: false) {
            if let upgrade, upgrade.serverIsOlder {
                Button(L10n.tr("Restart tmux Server…", comment: "Version mismatch page button")) {
                    restartPlan = upgrade.serverRestartPlan()
                }
                .buttonStyle(.bordered)
                .disabled(upgrade.state == .running)
                .imuxHandCursor(upgrade.state != .running)
            }
        }
        server.detailFooter = AnyView(socketLine)
        return VStack(spacing: 0) {
            tmux
            server
        }
        .task { await upgrade?.refresh() }
        .sheet(item: $restartPlan) { plan in
            RestartServerSheet(plan: plan, newVersion: upgrade?.clientVersion,
                               onCancel: { restartPlan = nil },
                               onConfirm: {
                                   restartPlan = nil
                                   upgrade?.restartServer()
                               })
        }
    }

    /// The socket gets its own row (owner decision, 2026-10-22): `-L default` used to hang to the right of the button, repeating the explanation when it was default and crowding the button.
    /// The name is monospaced and selectable -- with an isolated socket the terminal needs the same `-L` to connect.
    private var socketLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: "-L \(info.socketName)")
                .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                .foregroundStyle(IMuxColor.fg2)
                .textSelection(.enabled)
                .fixedSize()
            Text(TmuxUpgradeText.socketDetail(socketName: info.socketName))
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                .foregroundStyle(IMuxColor.fg3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var icon: some View {
        if let upgrade {
            switch upgrade.state {
            case .running:
                ProgressView().controlSize(.mini)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall))
            case .idle, .succeeded:
                if upgrade.brewStatus?.canUpgrade == true {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                        .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                }
            }
        }
    }
}

/// The explanation text of the two rows. Pure function, tests check it directly.
enum TmuxUpgradeText {
    @MainActor
    static func tmuxDetail(path: String?, upgrade: TmuxUpgrade?) -> String {
        let where_ = path ?? L10n.tr("Not connected", comment: "About page, tmux path")
        guard let upgrade else { return where_ }
        switch upgrade.state {
        case .running:
            return L10n.tr("Upgrading in the \(TmuxUpgradeCommand.sessionName) session…", comment: "About page")
        case .failed(let code):
            return L10n.tr("The last upgrade didn't finish (exit code \(Int(code))). The output is in the \(TmuxUpgradeCommand.sessionName) session.", comment: "About page")
        case .idle, .succeeded:
            guard let status = upgrade.brewStatus, status.outdated else { return where_ }
            if status.pinned {
                return L10n.tr("Homebrew has tmux \(status.latest), but tmux is pinned (brew pin).", comment: "About page")
            }
            return L10n.tr("Homebrew has tmux \(status.latest). Running sessions keep going while it upgrades.", comment: "About page")
        }
    }

    /// Has something to say only when the server is older than the tmux on disk; the socket is on a separate row (`socketDetail`).
    @MainActor
    static func serverDetail(upgrade: TmuxUpgrade?) -> String? {
        guard let upgrade, upgrade.serverIsOlder, let client = upgrade.clientVersion else { return nil }
        return L10n.tr("Still running the older version; tmux on disk is \(client). It switches over after all sessions are closed, or restart the server now.", comment: "About page")
    }

    static func socketDetail(socketName: String) -> String {
        socketName == "default"
            ? L10n.tr("Default socket: running tmux in a terminal reaches this same server.", comment: "About page, after -L <socket>")
            : L10n.tr("Isolated socket (MUX_SOCKET): add the same -L in a terminal to reach this server.", comment: "About page, after -L <socket>")
    }
}
