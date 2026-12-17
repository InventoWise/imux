import SwiftUI

/// An in-window overlay shown once after launch when the hook is an old version: explains what the new hook brings and lets the user choose on the spot.
///
/// Why not a banner: a banner has one line and cannot explain "what is this, what is it for"; if the user does not understand they do not click, all the new capabilities are in the hook,
/// and without updating they think "the feature has no effect" (measured user feedback). The style is the same set as the settings page (scrim + rounded-10 card),
/// but clicking the scrim does not close -- the user is required to make a choice; Esc equals "Later".
struct ShellHookUpdatePrompt: Equatable {
    enum Phase: Equatable {
        /// The hook file is an old version: update the file and reload the open panes.
        case offer
        /// The file is already the new version, `panes` open panes are still using the old hook: only reload.
        case applyOffer(panes: Int)
        case working
        /// Done: how many panes are loaded, how many wait for idle.
        case done(ShellHookReloadSummary)
    }

    let shell: ShellIntegrationShell
    var phase: Phase
    /// Hook file path (shown in the UI, in `~/...` form).
    let hookPath: String
    /// This time the hook file is to be replaced ("Update Now"), otherwise only reload ("Apply Now"). Decides which page to show while `.working`.
    let updatesFile: Bool

    init(shell: ShellIntegrationShell, phase: Phase = .offer, hookPath: String) {
        self.shell = shell
        self.phase = phase
        self.hookPath = hookPath
        if case .applyOffer = phase { updatesFile = false } else { updatesFile = true }
    }

    var isDone: Bool {
        if case .done = phase { return true }
        return false
    }
}

struct ShellHookUpdatePromptView: View {
    let prompt: ShellHookUpdatePrompt
    let onUpdate: () -> Void
    let onLater: () -> Void
    let onSkipVersion: () -> Void
    let onDone: () -> Void

    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            IMuxColor.dim
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {}   // swallow the click: do not close, and do not let the click fall through to the terminal behind
            card
                .frame(width: 460)
                .background(IMuxColor.panel)
                .clipShape(RoundedRectangle(cornerRadius: SettingsView.radius))
                .overlay(RoundedRectangle(cornerRadius: SettingsView.radius)
                    .strokeBorder(IMuxColor.menuBorder, lineWidth: 1))
                .shadow(color: .black.opacity(0.32), radius: 30, y: 18)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
        }
        // Grab the terminal's keyboard focus: characters typed while the popup is open must not land in the shell behind it.
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onExitCommand { prompt.isDone ? onDone() : onLater() }
    }

    private var working: Bool { prompt.phase == .working }

    @ViewBuilder private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch prompt.phase {
            case .offer: offer
            case .applyOffer(let panes): applyOffer(panes: panes)
            case .working: if prompt.updatesFile { offer } else { applyOffer(panes: nil) }
            case .done(let summary): done(summary)
            }
        }
        .padding(22)
    }

    // MARK: Update the hook file

    private var offer: some View {
        VStack(alignment: .leading, spacing: 16) {
            header(icon: "cursorarrow.click.2", title: L10n.tr("Better Terminal Input", comment: "Hook update prompt"),
                   subtitle: L10n.tr("The new shell hook lets you place the cursor on the command line with the mouse, just like a regular text field.", comment: "Hook update prompt"))
            VStack(alignment: .leading, spacing: 12) {
                // Hook version 4 (spec 2026-10-24-imux-per-session-history-design).
                benefit(icon: IMuxIcon.clock, title: L10n.tr("History per Session", comment: "Hook update prompt"),
                        text: L10n.tr("Each session keeps its own command history. After a session is restored, ↑ brings back that session's commands first; the title bar's ⌄ lists and searches them.", comment: "Hook update prompt"))
                benefit(icon: "cursorarrow.rays", title: L10n.tr("Click to Move the Cursor", comment: "Hook update prompt"),
                        text: L10n.tr("Click in the command you are editing to move the cursor before that character, without stepping with the arrow keys.", comment: "Hook update prompt"))
                if prompt.shell == .zsh {
                    benefit(icon: "bold", title: L10n.tr("Bold Input", comment: "Hook update prompt"),
                            text: L10n.tr("Commands you type are shown in bold, so commands stand apart from output when you scroll back.", comment: "Hook update prompt"))
                }
                benefit(icon: "arrow.triangle.2.circlepath", title: L10n.tr("Applies to Open Panes Too", comment: "Hook update prompt"),
                        text: L10n.tr("After updating, the hook reloads in open panes; panes running a program reload once they return to the prompt. Unsent input in idle panes is cleared.", comment: "Hook update prompt"))
                benefit(icon: "checkmark.shield", title: L10n.tr("Shell Config Stays Untouched", comment: "Hook update prompt"),
                        text: L10n.tr("Updating replaces only \(prompt.hookPath). Remove it any time in Settings → Shell Integration.", comment: "Hook update prompt"))
                autoApplyNote
            }
            HStack(spacing: 8) {
                Button(L10n.tr("Skip This Version", comment: "Hook update prompt"), action: onSkipVersion)
                    .buttonStyle(.plain)
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                    .foregroundStyle(IMuxColor.fg3)
                    .imuxHandCursor()
                    .disabled(working)
                Spacer()
                actions(primary: working ? L10n.tr("Updating…", comment: "Hook update prompt") : L10n.tr("Update Now", comment: "Hook update prompt"))
            }
            .padding(.top, 4)
        }
    }

    // MARK: File is already new, open panes still old

    private func applyOffer(panes: Int?) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            header(icon: "arrow.triangle.2.circlepath", title: L10n.tr("Apply the New Hook", comment: "Hook update prompt"),
                   subtitle: panes.map { count in
                       L10n.tr("\(count) open panes still use the old shell hook, so features like click-to-move-cursor aren't active yet.", comment: "Hook update prompt")
                   } ?? L10n.tr("Open panes still use the old shell hook, so features like click-to-move-cursor aren't active yet.", comment: "Hook update prompt"))
            VStack(alignment: .leading, spacing: 12) {
                benefit(icon: "terminal", title: L10n.tr("Reloads Automatically", comment: "Hook update prompt"),
                        text: L10n.tr("Runs source \(prompt.hookPath) in idle panes; panes running a program do it once they return to the prompt. Unsent input in idle panes is cleared.", comment: "Hook update prompt"))
                benefit(icon: "info.circle", title: L10n.tr("Restarting iMux Isn't Enough", comment: "Hook update prompt"),
                        text: L10n.tr("Shells run in tmux, so restarting iMux doesn't restart them; the old hook stays loaded.", comment: "Hook update prompt"))
                autoApplyNote
            }
            HStack(spacing: 8) {
                Spacer()
                actions(primary: working ? L10n.tr("Applying…", comment: "Hook update prompt") : L10n.tr("Apply Now", comment: "Hook update prompt"))
            }
            .padding(.top, 4)
        }
    }

    private var autoApplyNote: some View {
        benefit(icon: "bolt.badge.automatic", title: L10n.tr("Automatic from Now On", comment: "Hook update prompt"),
                text: L10n.tr("After you confirm once, future hook updates and reloads happen automatically when iMux starts, without asking.", comment: "Hook update prompt"))
    }

    private func actions(primary: String) -> some View {
        HStack(spacing: 8) {
            PromptButton(title: L10n.tr("Later", comment: "Hook update prompt"), primary: false, action: onLater)
                .disabled(working)
            PromptButton(title: primary, primary: true, action: onUpdate)
                .disabled(working)
                .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: Done

    private func done(_ summary: ShellHookReloadSummary) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            header(icon: "checkmark.circle.fill",
                   title: prompt.updatesFile ? L10n.tr("Update Complete", comment: "Hook update prompt") : L10n.tr("Applied", comment: "Hook update prompt"),
                   subtitle: L10n.tr("New panes pick it up right away.", comment: "Hook update prompt"))
            VStack(alignment: .leading, spacing: 8) {
                if summary.applied > 0 {
                    line(L10n.tr("Reloaded the hook in \(summary.applied) panes; it takes effect from the next prompt.", comment: "Hook update prompt"))
                }
                if summary.waiting > 0 {
                    line(L10n.tr("\(summary.waiting) panes are running a program and will reload once they return to the prompt.", comment: "Hook update prompt"))
                }
            }
            HStack {
                Spacer()
                PromptButton(title: L10n.tr("Done", comment: "Sheet button"), primary: true, action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(IMuxMetric.ui(IMuxMetric.fontBody))
            .foregroundStyle(IMuxColor.fg2)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Parts

    private func header(icon: String, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(IMuxColor.accent)
                .frame(width: 34)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(IMuxColor.fg)
                Text(subtitle)
                    .font(IMuxMetric.ui(IMuxMetric.fontRow))
                    .foregroundStyle(IMuxColor.fg2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func benefit(icon: String, title: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundStyle(IMuxColor.accent)
                .frame(width: 34)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(IMuxMetric.ui(IMuxMetric.fontRow, .medium))
                    .foregroundStyle(IMuxColor.fg)
                Text(text)
                    .font(IMuxMetric.ui(IMuxMetric.fontBody))
                    .foregroundStyle(IMuxColor.fg2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Buttons in the popup: one size bigger than the ports panel set (11pt), the primary button solid, to be found at a glance.
private struct PromptButton: View {
    let title: String
    let primary: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(IMuxMetric.ui(IMuxMetric.fontRow, primary ? .semibold : .regular))
                .foregroundStyle(primary ? Color.white : IMuxColor.fg)
                .padding(.horizontal, 16).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(primary ? IMuxColor.accent : IMuxColor.btn))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(primary ? Color.clear : IMuxColor.sep, lineWidth: 1))
                .opacity(isEnabled ? 1 : 0.6)
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
    }
}
