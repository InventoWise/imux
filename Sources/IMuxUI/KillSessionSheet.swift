import SwiftUI

/// Confirmation for killing a session (design view 7.4).
///
/// **Two design invariants live in this file; read before changing:**
///
/// 1. **A destructive action gets weak visuals; Cancel is the default focus.** "Kill" is an outlined button with red text;
///    "Cancel" is a solid accent button with a focus ring and accepts Return. The consequence of an accidental Return must be
///    "nothing happened", not "a room full of processes is gone".
/// 2. **It must list exactly what will be destroyed.** Not a vague "are you sure", but each window's name and its
///    current foreground command: what the user needs to see is "these are the things I am about to kill", not an abstract number.
struct KillSessionSheet: View {
    let sessionName: String
    let plan: SessionKillPlan
    /// The session's working directory, listed at the end of the list: two sessions with the same name in two repos is the norm.
    let path: String?
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            doomedList.padding(.top, 14)
            actions.padding(.top, 14)
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 16)
        .frame(width: 440)
        .background(IMuxColor.sheet)
        .onExitCommand(perform: onCancel)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            // App mark. The design draws `mux` in a 52pt square: not an icon asset,
            // just glyphs, so do the same here instead of looking for an image.
            Text(verbatim: "mux")
                .font(IMuxMetric.mono(IMuxMetric.fontRow))
                .foregroundStyle(IMuxColor.fg2)
                .frame(width: 52, height: 52)
                .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusOverlay)
                    .fill(IMuxColor.iconTile))
                .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusOverlay)
                    .strokeBorder(IMuxColor.sep, lineWidth: 1))
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.tr("Kill session “\(sessionName)”?", comment: "Kill session sheet title"))
                    .font(IMuxMetric.ui(IMuxMetric.fontRow, .bold))
                    .foregroundStyle(IMuxColor.fg)
                Text(L10n.tr("Its \(plan.doomed.count) windows stop immediately, along with every program in them. This cannot be undone, and unsaved work will be lost.", comment: "Kill session sheet"))
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                    .foregroundStyle(IMuxColor.fg2)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var doomedList: some View {
        VStack(spacing: 0) {
            ForEach(Array(plan.doomed.enumerated()), id: \.offset) { index, window in
                HStack(spacing: 10) {
                    Text(verbatim: "\(index)")
                        .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                        .foregroundStyle(IMuxColor.fg3)
                        .frame(width: 16, alignment: .leading)
                    Text(window.name)
                        .font(IMuxMetric.ui(IMuxMetric.fontBody))
                        .foregroundStyle(IMuxColor.fg)
                        .lineLimit(1)
                    Spacer(minLength: 10)
                    Text(window.command)
                        .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                        .foregroundStyle(IMuxColor.fg2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .overlay(alignment: .bottom) { IMuxSeparator(.horizontal) }
            }
            if let path {
                Text(verbatim: path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                    .foregroundStyle(IMuxColor.fg3)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            }
        }
        .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusTab).fill(IMuxColor.field))
        .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusTab)
            .strokeBorder(IMuxColor.sep, lineWidth: 1))
    }

    private var actions: some View {
        HStack(alignment: .center, spacing: 10) {
            Spacer(minLength: 0)
            // Destructive button: outlined + red text, **accepts no shortcut keys**. To kill it you must aim and click.
            Button(L10n.tr("Kill", comment: "Kill session sheet button"), action: onConfirm)
                .buttonStyle(.plain)
                .imuxHandCursor()
                .font(IMuxMetric.ui(IMuxMetric.fontRow))
                .foregroundStyle(IMuxColor.danger)
                .padding(.horizontal, 14)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(IMuxColor.btn))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(IMuxColor.sep, lineWidth: 1))
            // Cancel is the default action: Return goes here.
            Button(L10n.tr("Cancel", comment: "Sheet button"), action: onCancel)
                .buttonStyle(.plain)
                .imuxHandCursor()
                .font(IMuxMetric.ui(IMuxMetric.fontRow))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(IMuxColor.accent))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(IMuxColor.focusRing, lineWidth: 3)
                    .padding(-2))
                .keyboardShortcut(.defaultAction)
        }
    }
}
