import CommandBook
import SwiftUI

/// Launch panel (spec §8.4): restarting commands stopped with the terminal and launching projects both show the list here first.
///
/// An in-window overlay, not the system `.sheet`: the system sheet's corner radius is fixed at about 20pt, inconsistent with the settings page (10pt) (owner decision, 2026-10-17).
/// Same shell as the settings page: scrim, corner radius `SettingsView.radius`, top-right ×, Esc to close; groups use the settings page cards.
/// Each row has "Ignore / Launch" on the right; "Launch all" appears only when two or more entries can launch (reason in `LaunchSheetModel`).
struct LaunchSheetView: View {
    @Bindable var model: LaunchSheetModel
    let session: IMuxSession
    let onClose: () -> Void

    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            IMuxColor.dim
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onClose)
            card
                .frame(width: 540)
                .background(IMuxColor.panel)
                .clipShape(RoundedRectangle(cornerRadius: SettingsView.radius))
                .overlay(RoundedRectangle(cornerRadius: SettingsView.radius)
                    .strokeBorder(IMuxColor.menuBorder, lineWidth: 1))
                .shadow(color: .black.opacity(0.32), radius: 30, y: 18)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
        }
        // Take the terminal's keyboard focus: typing while the panel is open must not land in the shell behind it.
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onExitCommand(perform: onClose)
        // With everything ignored there is nothing left to look at, so close.
        .onChange(of: model.visibleGroups.isEmpty) { _, empty in if empty { onClose() } }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(model.visibleGroups) { group in
                        SettingsSection(group.title) {
                            ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                                row(item, showsSeparator: index < group.items.count - 1)
                            }
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
            footer
        }
        .padding(20)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.offer.headline)
                    .font(IMuxMetric.ui(15, .semibold))
                    .foregroundStyle(IMuxColor.fg)
                if let note = model.offer.staleNote {
                    Text(note)
                        .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                        .foregroundStyle(IMuxColor.fg3)
                }
            }
            Spacer(minLength: 0)
            IMuxIconButton(IMuxIcon.close, label: L10n.tr("Close (Esc)", comment: "Launch sheet close button"),
                           size: 13, color: IMuxColor.fg2, action: onClose)
        }
    }

    @ViewBuilder private var footer: some View {
        if model.isFinished {
            HStack {
                Spacer()
                Button(L10n.tr("Done", comment: "Sheet button"), action: onClose)
                    .imuxButton(.accent)
                    .keyboardShortcut(.defaultAction)
            }
        } else if model.showsStartAll {
            HStack {
                Spacer()
                Button(model.startAllTitle) { Task { await model.startAll(using: session) } }
                    .imuxButton(.accent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isLaunching)
            }
        }
    }

    /// Three layers per row (owner decision, 2026-10-24): name (what it is at a glance) → full command (at most two lines, middle-truncated if longer) → directory
    /// (the last component always complete). Previously the first line was the command, tail-truncated: an absolute path like `/Applications/Xcode.app/…/git diff`
    /// filled a line with one prefix and the real program and arguments were cut off. Click the command or directory to copy (same as the runbook detail).
    private func row(_ item: RestartOffer.Item, showsSeparator: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                if item.isShellOnly {
                    // A window from the auto backup with no command: only open the window, do not type a command.
                    Text(L10n.tr("Window “\(item.window ?? "")” (shell only)", comment: "Launch sheet row; a window restored without a command"))
                        .font(IMuxMetric.ui(IMuxMetric.fontBody))
                        .foregroundStyle(IMuxColor.fg)
                        .lineLimit(1)
                } else {
                    Text(verbatim: item.displayName)
                        .font(IMuxMetric.ui(IMuxMetric.fontBody, .semibold))
                        .foregroundStyle(IMuxColor.fg)
                        .lineLimit(1).truncationMode(.tail)
                        .help("\(item.command)\n\(item.cwd)")
                    // When the name is the command text itself (a short command), do not write it twice.
                    if item.displayName != item.command {
                        CopyableText(item.command, maxLines: 2, truncation: .middle,
                                     fontSize: IMuxMetric.fontSmall, color: IMuxColor.fg2)
                            .padding(.leading, -6)
                    }
                }
                CopyableText(RunbookText.folder(item.cwd, home: NSHomeDirectory()), payload: item.cwd,
                             monospaced: false, fontSize: IMuxMetric.fontSmall, color: IMuxColor.fg3,
                             pinsLastPathComponent: true)
                    .padding(.leading, -6)
                if case .failed(let reason) = model.outcomes[item.entryID] {
                    Label(reason, systemImage: IMuxIcon.warning)
                        .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                        .foregroundStyle(IMuxColor.danger)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing(item)
        }
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) { if showsSeparator { IMuxSeparator(.horizontal) } }
    }

    /// State is not conveyed by color alone: icon plus text.
    @ViewBuilder private func trailing(_ item: RestartOffer.Item) -> some View {
        if model.isAlreadyRunning(item.entryID) {
            status(L10n.tr("Already running", comment: "Launch sheet row"), icon: IMuxIcon.check, color: IMuxColor.fg3)
        } else if model.isLaunched(item.entryID) {
            status(L10n.tr("Started", comment: "Launch sheet row"), icon: IMuxIcon.check, color: IMuxColor.running)
        } else if model.launching.contains(item.entryID) {
            ProgressView().controlSize(.small)
        } else {
            HStack(spacing: 6) {
                if item.needsCompletion {
                    status(L10n.tr("Needs completing", comment: "Command status: has redacted parts to fill in"),
                           icon: IMuxIcon.warning, color: IMuxColor.warn)
                }
                Button(L10n.tr("Ignore", comment: "Launch sheet row button; drops the command from the list"),
                       action: { model.ignore(item) })
                    .imuxButton(.cancel)
                    .disabled(model.isLaunching)
                if !item.needsCompletion {
                    Button(L10n.tr("Start", comment: "Launch sheet row button")) {
                        Task { await model.start(item, using: session) }
                    }
                    .imuxButton(.plain)
                    .disabled(model.isLaunching)
                }
            }
        }
    }

    private func status(_ text: String, icon: String, color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(IMuxMetric.ui(IMuxMetric.fontSmall))
            .foregroundStyle(color)
    }
}
