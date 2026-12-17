import SwiftUI

/// The two ways out on the version mismatch page (`RecoveryPrompt.versionMismatch`).
/// "Continue with the matching tmux" is the primary button -- it keeps all sessions; "Restart server" is the secondary button, and a click lists first and then confirms.
struct TmuxVersionMismatchPanel: View {
    let mismatch: TmuxVersionMismatch
    let session: IMuxSession
    @State private var restartPlan: ServerRestartPlan?
    @State private var loadingPlan = false

    var body: some View {
        VStack(spacing: 10) {
            if let matching = mismatch.matchingTmux {
                Button(mismatch.serverVersion.map { L10n.tr("Use tmux \($0)", comment: "Version mismatch page button") }
                       ?? L10n.tr("Use the Matching tmux", comment: "Version mismatch page button")) {
                    Task { await session.useTmux(matching, version: mismatch.serverVersion) }
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .imuxHandCursor()
                Text(L10n.tr("Keeps your sessions running: iMux uses \(matching) until the server restarts.", comment: "Version mismatch page"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }
            if let tool = mismatch.serverTool {
                Button(L10n.tr("Restart tmux Server…", comment: "Version mismatch page button")) {
                    loadingPlan = true
                    Task {
                        let plan = await session.serverRestartPlan(tool: tool)
                        loadingPlan = false
                        if let plan { restartPlan = plan } else { await session.reconnect() }
                    }
                }
                .controlSize(.large)
                .disabled(loadingPlan)
                .imuxHandCursor()
            }
        }
        .sheet(item: $restartPlan) { plan in
            RestartServerSheet(plan: plan, newVersion: mismatch.clientVersion,
                               onCancel: { restartPlan = nil },
                               onConfirm: {
                                   restartPlan = nil
                                   Task { await session.restartServer(plan) }
                               })
        }
    }
}

/// Confirmation for restarting the tmux server. The same two invariants as `KillSessionSheet`: Cancel is the default (takes Return),
/// the destructive button is visually weak and takes no shortcut; the sessions to be ended and the programs in them are listed one by one.
struct RestartServerSheet: View {
    let plan: ServerRestartPlan
    /// The server's version after the restart (the tmux currently found); nil = unreadable, not mentioned.
    let newVersion: String?
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.tr("Restart the tmux server?", comment: "Restart server sheet title"))
                .font(IMuxMetric.ui(IMuxMetric.fontRow, .bold))
                .foregroundStyle(IMuxColor.fg)
            Text(message)
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                .foregroundStyle(IMuxColor.fg2)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
            if !plan.sessions.isEmpty { doomedList }
            actions
        }
        .padding(20)
        .frame(width: 440)
        .background(IMuxColor.sheet)
        .onExitCommand(perform: onCancel)
    }

    private var message: String {
        let ends = L10n.tr("All \(plan.sessions.count) sessions end immediately, along with every program in them. This cannot be undone, and unsaved work will be lost.", comment: "Restart server sheet")
        // Both entry points (the version mismatch page, "About iMux") set `serverRestartRequested` after confirmation, and the auto recovery runs commands together.
        let back = L10n.tr("Afterwards iMux rebuilds the sessions from the auto backup and restarts the commands the Runbook knows about.", comment: "Restart server sheet")
        guard let newVersion else { return ends + " " + back }
        return ends + " " + L10n.tr("The next server runs tmux \(newVersion).", comment: "Restart server sheet") + " " + back
    }

    private var doomedList: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(plan.sessions.enumerated()), id: \.offset) { _, doomed in
                    HStack(spacing: 10) {
                        Text(doomed.session)
                            .font(IMuxMetric.ui(IMuxMetric.fontBody))
                            .foregroundStyle(IMuxColor.fg)
                            .lineLimit(1)
                        Spacer(minLength: 10)
                        Text(doomed.commands.joined(separator: ", "))
                            .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                            .foregroundStyle(IMuxColor.fg2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .overlay(alignment: .bottom) { IMuxSeparator(.horizontal) }
                }
            }
        }
        .frame(maxHeight: 220)
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusTab).fill(IMuxColor.field))
        .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusTab).strokeBorder(IMuxColor.sep, lineWidth: 1))
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)
            Button(L10n.tr("Restart Server", comment: "Restart server sheet button"), action: onConfirm)
                .buttonStyle(.plain)
                .imuxHandCursor()
                .font(IMuxMetric.ui(IMuxMetric.fontRow))
                .foregroundStyle(IMuxColor.danger)
                .padding(.horizontal, 14)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(IMuxColor.btn))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(IMuxColor.sep, lineWidth: 1))
            Button(L10n.tr("Cancel", comment: "Sheet button"), action: onCancel)
                .buttonStyle(.plain)
                .imuxHandCursor()
                .font(IMuxMetric.ui(IMuxMetric.fontRow))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(IMuxColor.accent))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(IMuxColor.focusRing, lineWidth: 3).padding(-2))
                .keyboardShortcut(.defaultAction)
        }
    }
}
