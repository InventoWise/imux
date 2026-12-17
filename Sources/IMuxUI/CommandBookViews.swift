import CommandBook
import SwiftUI

/// The spot between the tab strip and the terminal (the same spot and the same styling as `PortConflictBanner`):
/// the command book's problem hint and the "install shell integration" hint. The restart offer is not here; it moved to the bottom of the left column (`SidebarRestartCard`). **Never steals keyboard focus**: the user may be typing when it appears.
/// The banner is persistent, not a toast — this is something pending (ui-ux-pro-max: a toast should vanish within 3–5 seconds).
struct CommandBookBannerSlot: View {
    @Environment(CommandBookCoordinator.self) private var coordinator: CommandBookCoordinator?

    var body: some View {
        if let coordinator {
            if let problem = coordinator.visibleProblem {
                CommandBookBanner(icon: IMuxIcon.warning, tint: IMuxColor.bell, background: IMuxColor.warnBg,
                                  border: IMuxColor.warnBorder, title: problem, detail: nil,
                                  actionTitle: nil, onAction: {},
                                  onDismiss: { coordinator.problemDismissed = true })
            }
            if let hint = coordinator.shellHint {
                switch hint {
                case .install:
                    CommandBookBanner(icon: IMuxIcon.shellIntegration, tint: IMuxColor.accent,
                                      background: IMuxColor.headOn, border: IMuxColor.sep,
                                      title: L10n.tr("Enable shell integration to see whether each command succeeded", comment: "Banner"),
                                      detail: L10n.tr("The status bar, failure marks, and click-to-move-cursor all rely on it", comment: "Banner"),
                                      actionTitle: L10n.tr("Open Settings…", comment: "Banner button"), onAction: { coordinator.presentShellIntegration() },
                                      onDismiss: { coordinator.dismissShellHint() })
                case .update:
                    // An old hook goes through the launch popup (`ShellHookUpdatePrompt`): a one-line banner cannot explain what the new hook brings.
                    EmptyView()
                case .repair:
                    CommandBookBanner(icon: IMuxIcon.warning, tint: IMuxColor.bell,
                                      background: IMuxColor.warnBg, border: IMuxColor.warnBorder,
                                      title: L10n.tr("Shell integration is incomplete", comment: "Banner"),
                                      detail: L10n.tr("Failure marks and click-to-move-cursor may not work", comment: "Banner"),
                                      actionTitle: L10n.tr("Open Settings…", comment: "Banner button"), onAction: { coordinator.presentShellIntegration() },
                                      onDismiss: { coordinator.dismissShellHint() })
                }
            }
        }
    }
}

private struct CommandBookBanner: View {
    let icon: String
    let tint: Color
    let background: Color
    let border: Color
    let title: String
    let detail: String?
    let actionTitle: String?
    let onAction: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon).foregroundStyle(tint).accessibilityHidden(true)
            Text(title)
                .font(IMuxMetric.ui(IMuxMetric.fontBody, .semibold))
                .foregroundStyle(IMuxColor.fg)
                .lineLimit(1)
            if let detail {
                Text(detail)
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall, .regular))
                    .foregroundStyle(IMuxColor.fg2)
                    .lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            if let actionTitle { Button(actionTitle, action: onAction).imuxButton(.accent) }
            IMuxIconButton(IMuxIcon.close, label: L10n.tr("Dismiss", comment: "Restart card close button"), size: 11, color: IMuxColor.fg3,
                           action: onDismiss)
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(background)
        .overlay(alignment: .bottom) { IMuxSeparator(.horizontal, color: border) }
        .focusable(false)
    }
}

/// "N commands were terminated with the terminal": the card at the bottom of the left column, above the Settings entry (owner decision, 2026-10-16).
/// Amber tone: the commands were interrupted passively and need attention, but it is not an error (no red); nor is it an optional new feature (no blue).
/// It used to be a banner at the top of the terminal area, taking a whole strip across and pushing the terminal down; this is not urgent, and visible at the bottom of the sidebar is enough.
/// The sidebar is 200–400 wide and cannot fit one line, so it is stacked vertically: title and description can wrap, with the button below.
/// It is not visible when the sidebar is collapsed; the menu bar "Commands → Restart Commands Lost with the Terminal…" is the permanent entry.
struct SidebarRestartCard: View {
    let offer: RestartOffer
    let onOpen: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: IMuxIcon.restart)
                    .font(.system(size: 13))
                    .foregroundStyle(IMuxColor.warn)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(offer.headline)
                        .font(IMuxMetric.ui(IMuxMetric.fontBody, .semibold))
                        .foregroundStyle(IMuxColor.fg)
                        .fixedSize(horizontal: false, vertical: true)
                    if let note = offer.staleNote {
                        Text(note)
                            .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                            .foregroundStyle(IMuxColor.fg2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                IMuxIconButton(IMuxIcon.close, label: L10n.tr("Dismiss", comment: "Restart card close button"), size: 11,
                               color: IMuxColor.fg3, action: onDismiss)
            }
            Button(L10n.tr("Reopen…", comment: "Restart card button; opens the restart sheet"), action: onOpen)
                .imuxButton(.plain)
                .padding(.leading, 21)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(IMuxColor.warnBg))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(IMuxColor.warnBorder, lineWidth: 1))
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
        .focusable(false)
    }
}

/// The entry on the recovery page: with no sessions (the server is not there after boot), this is where to restart (spec §7.3).
struct RecoveryRestartButton: View {
    @Environment(CommandBookCoordinator.self) private var coordinator: CommandBookCoordinator?
    /// It is the primary button on the "No sessions available" page; on the "Disconnected" page the primary action is reconnect, and this steps down one level.
    var prominent = true

    // After the server is gone, auto backup is the main way out, and the recovery page gives its entry (spec 2026-10-18 §5); the "Disconnected" page gives it too:
    // after `kill-server` it lands on this page first, and the user should not have to click "Reconnect" first to see it. There is just one button, see `RecoveryRestore`.
    var body: some View {
        if let coordinator, let restore = coordinator.recoveryRestore {
            let button = Button(Self.title(restore)) { Task { await coordinator.performRecoveryRestore() } }
                .controlSize(.large)
                .imuxHandCursor()
            if prominent {
                button.buttonStyle(.borderedProminent)
            } else {
                button.buttonStyle(.bordered)
            }
        }
    }

    static func title(_ restore: CommandBookCoordinator.RecoveryRestore) -> String {
        switch restore {
        case .sessions(let count): L10n.tr("Restore the Last \(count) Sessions…", comment: "Recovery page button")
        case .commands(let count): L10n.tr("Restart the \(count) Commands That Were Running…", comment: "Recovery page button")
        }
    }
}

/// The command book's overlays: launch sheet, edit / add sheet, group edit sheet, ⇧⌘K quick launch overlay.
struct CommandBookSheets: ViewModifier {
    @Environment(CommandBookCoordinator.self) private var coordinator: CommandBookCoordinator?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let coordinator {
            content
                // The edit sheet and the group edit sheet each hang on a background view: not relying on the behavior of "several `.sheet`s stacked on one view".
                // Overlays never appear together (the coordinator guarantees only one is open at a time).
                .background {
                    Color.clear.sheet(item: Bindable(coordinator).editor) { model in
                        EntryEditorView(model: model, coordinator: coordinator)
                    }
                }
                .background {
                    Color.clear.sheet(item: Bindable(coordinator).projectEditor) { model in
                        ProjectEditorView(model: model, coordinator: coordinator)
                    }
                }
                .overlay {
                    if let launch = coordinator.launchSheet {
                        LaunchSheetView(model: launch, session: coordinator.session) { coordinator.launchSheet = nil }
                    }
                }
                .overlay {
                    if let quickLaunch = coordinator.quickLaunch {
                        QuickLaunchView(model: quickLaunch, coordinator: coordinator)
                    }
                }
                .overlay {
                    if let settings = coordinator.settings {
                        SettingsView(model: settings) { coordinator.settings = nil }
                    }
                }
                .overlay {
                    if let prompt = coordinator.shellUpdatePrompt {
                        ShellHookUpdatePromptView(prompt: prompt,
                                                  onUpdate: { coordinator.acceptShellUpdate() },
                                                  onLater: { coordinator.postponeShellUpdate() },
                                                  onSkipVersion: { coordinator.skipShellUpdateVersion() },
                                                  onDone: { coordinator.finishShellUpdate() })
                    }
                }
        } else {
            content
        }
    }
}

