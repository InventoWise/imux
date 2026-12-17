import AppKit
import CommandBook
import SwiftTerm
import SwiftUI

// Parts of the Runbook view (`RunbookView`): it used to share one file with the sidebar panel `CommandPanelView`;
// after the panel moved into the main area (spec 2026-10-22-imux-runbook-main-view-design) they were split out here.

// MARK: - Group header button

/// "Start All" for the target group: a small capsule button with text, the only accent-colored element on the group header.
struct RunbookLaunchButton: View {
    var title: String?
    var help: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: IMuxIcon.play).font(.system(size: 8))
                Text(title ?? L10n.tr("Start All", comment: "Project header button")).font(IMuxMetric.ui(IMuxMetric.fontSmall, .medium))
            }
            .foregroundStyle(IMuxColor.accent)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(Capsule().fill(hovering ? IMuxColor.accentBg : .clear))
            .overlay(Capsule().strokeBorder(IMuxColor.accentBorder, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        .onHover { hovering = $0 }
        .animation(IMuxMetric.hover, value: hovering)
        .help(help ?? L10n.tr("Start the commands in this project that aren't running (shows a list first)", comment: "Project header button"))
    }
}

// MARK: - Status

/// Status at the left of a row: running = solid green dot, not running = hollow gray ring, needs completion = orange exclamation mark. Color is only an aid; the subtitle has text.
struct RunbookStatusGlyph: View {
    let status: CommandCatalog.Status
    /// Drawn on a solid accent background (selected row): the shape stays, the color becomes white.
    var onAccent = false

    var body: some View {
        switch status {
        case .runningInTmux, .runningExternally:
            Circle().fill(onAccent ? Color.white : IMuxColor.running).frame(width: 7, height: 7)
        case .idle:
            Circle().strokeBorder(onAccent ? Color.white.opacity(0.85) : IMuxColor.fg3, lineWidth: 1).frame(width: 7, height: 7)
        case .needsCompletion:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 10))
                .foregroundStyle(onAccent ? Color.white : IMuxColor.warn)
        }
    }
}

/// Row text (pure function, testable).
enum RunbookText {
    /// When it was last seen running, coarse to minute / hour / day is enough: used only to judge "has it been unused for a long time".
    static func relative(_ date: Date, now: Date) -> String {
        let age = max(0, now.timeIntervalSince(date))
        switch age {
        case ..<60: return L10n.tr("Just now", comment: "Relative time")
        case ..<3_600: return L10n.tr("\(Int(age / 60)) minutes ago", comment: "Relative time")
        case ..<86_400: return L10n.tr("\(Int(age / 3_600)) hours ago", comment: "Relative time")
        case ..<(86_400 * 60): return L10n.tr("\(Int(age / 86_400)) days ago", comment: "Relative time")
        default: return L10n.tr("\(Int(age / (86_400 * 30))) months ago", comment: "Relative time")
        }
    }
}

// MARK: - "+" menu button

/// An icon button that pops a native menu when pressed (not SwiftUI `Menu`: its label loses the hover background).
/// The "..." at the end of a sidebar session row uses it too (`side` is made smaller so the row does not grow taller).
struct RunbookMenuButton: View {
    let symbol: String
    let label: String
    let items: () -> [BlockMenuItem]
    /// Side length of the square hit area and hover background.
    var side: CGFloat = 26
    @State private var hovering = false
    @State private var frameInWindow: CGRect = .zero

    var body: some View {
        Button { BlockMenuItem.popUp(items(), below: frameInWindow) } label: {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovering ? IMuxColor.fg : IMuxColor.fg2)
                .frame(width: side, height: side)
                .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? IMuxColor.sel : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        .onHover { hovering = $0 }
        .animation(IMuxMetric.hover, value: hovering)
        .background(GeometryReader { geometry in
            Color.clear.onChange(of: geometry.frame(in: .global), initial: true) { _, frame in
                frameInWindow = frame
            }
        })
        .help(label)
        .accessibilityLabel(label)
    }
}

// MARK: - Hidden and rules (popover)

struct RunbookManageView: View {
    let coordinator: CommandBookCoordinator

    var body: some View {
        let document = coordinator.store.document
        let hidden = CommandCatalog.hiddenRows(document, query: "", home: NSHomeDirectory())
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if !hidden.isEmpty {
                    title(L10n.tr("Hidden", comment: "Manage page section"), note: L10n.tr("Not shown in the list, but still recorded", comment: "Manage page section"))
                    ForEach(hidden) { row in
                        line {
                            Text(verbatim: row.entry.command)
                                .font(IMuxMetric.mono(IMuxMetric.fontBody))
                                .foregroundStyle(IMuxColor.fg2)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .help(QuickLaunchRow.helpText(row))
                            Button(L10n.tr("Unhide", comment: "Manage page button")) { coordinator.unhide(row.id) }.imuxButton(.plain)
                        }
                    }
                }
                if !document.hideRules.isEmpty {
                    title(L10n.tr("Not Collected", comment: "Manage page section"), note: L10n.tr("Matching commands are no longer recorded", comment: "Manage page section"))
                        .padding(.top, hidden.isEmpty ? 0 : 10)
                    ForEach(document.hideRules) { rule in
                        line {
                            Text(rule.label)
                                .font(IMuxMetric.ui(IMuxMetric.fontBody))
                                .foregroundStyle(IMuxColor.fg2)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Button(L10n.tr("Remove", comment: "Manage page button")) { coordinator.removeRule(rule.id) }.imuxButton(.plain)
                        }
                    }
                }
            }
            .padding(12)
        }
        .frame(width: 320)
        .frame(maxHeight: 380)
    }

    private func title(_ text: String, note: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(text).font(IMuxMetric.ui(IMuxMetric.fontBody, .semibold)).foregroundStyle(IMuxColor.fg)
            Text(note).font(IMuxMetric.ui(IMuxMetric.fontSmall)).foregroundStyle(IMuxColor.fg3)
        }
        .padding(.bottom, 6)
    }

    private func line(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 8) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
    }
}

/// Key criteria of the panel (pure functions, testable).
enum CommandPanelKeys {
    /// ⌘Z: there is an undoable action and focus is not in text input or the terminal. ⇧⌘Z is redo and is not claimed. The check looks only at these four modifier keys
    /// (with Caps Lock on, `flags == .command` would miss; for the reason see `PaneShortcut.meaningfulModifiers`).
    static func isUndo(modifiers: NSEvent.ModifierFlags, characters: String?, focusTakesKeys: Bool,
                       canUndo: Bool) -> Bool {
        canUndo && !focusTakesKeys
            && modifiers.intersection([.command, .option, .control, .shift]) == .command
            && characters?.lowercased() == "z"
    }
}
