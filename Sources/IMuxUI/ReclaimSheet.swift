import SwiftUI

/// Second confirmation for "Reclaim Memory" (spec 2026-10-16-imux-memory-design §3.6).
///
/// The same rules as `KillSessionSheet`:
/// 1. **The destructive button is visually weak, Cancel is the default** (takes Return). The consequence of an accidental Return must be that nothing happens.
/// 2. **State the benefit and the risk**: the benefit is how much can be reclaimed and whether it climbs back; the risk is what gets interrupted; plus the verbatim command about to run.
struct ReclaimSheet: View {
    let plan: ReclaimPlan
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(plan.title)
                .font(IMuxMetric.ui(IMuxMetric.fontRow, .bold))
                .foregroundStyle(IMuxColor.fg)
            section(L10n.tr("Benefit", comment: "Reclaim sheet section"), [plan.benefit], tint: IMuxColor.fg2)
            section(L10n.tr("Risks", comment: "Reclaim sheet section"), plan.risks, tint: IMuxColor.warn)
            Text(plan.steps)
                .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                .foregroundStyle(IMuxColor.fg2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusTab).fill(IMuxColor.field))
                .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusTab)
                    .strokeBorder(IMuxColor.sep, lineWidth: 1))
            actions
        }
        .padding(20)
        .frame(width: 440)
        .background(IMuxColor.sheet)
        .onExitCommand(perform: onCancel)
    }

    private func section(_ title: String, _ lines: [String], tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(IMuxMetric.ui(IMuxMetric.fontSmall, .semibold))
                .foregroundStyle(IMuxColor.fg3)
            ForEach(lines, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Circle().fill(tint).frame(width: 4, height: 4)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 3 }
                    Text(line)
                        .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                        .foregroundStyle(IMuxColor.fg)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)
            // Destructive button: outline + red text, takes no shortcut.
            Button(plan.restarts ? L10n.tr("Restart", comment: "Reclaim sheet button") : L10n.tr("Stop", comment: "Reclaim sheet button"), action: onConfirm)
                .buttonStyle(.plain)
                .imuxHandCursor()
                .font(IMuxMetric.ui(IMuxMetric.fontRow))
                .foregroundStyle(IMuxColor.danger)
                .padding(.horizontal, 14)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(IMuxColor.btn))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(IMuxColor.sep, lineWidth: 1))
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
