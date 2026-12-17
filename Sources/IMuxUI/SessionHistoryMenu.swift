import AppKit
import SwiftUI

/// The history dropdown left of "lines" in the title bar (spec 2026-10-24-imux-per-session-history-design §4): the latest 50 commands of this session,
/// searchable; a click selects, a double click / ↩ replaces what is already typed on the focused pane's command line (no Return), ⌘↩ replaces and presses Return; when the foreground is not a shell it only copies.
struct SessionHistoryContext {
    let sessionName: String
    /// Reads the file once on each open (<= 256 KB, milliseconds): no cache, no watching.
    let load: () -> [SessionHistory.Entry]
    /// The program running in the focused pane's foreground; nil = idle at a shell prompt, so filling in is possible.
    let busyCommand: String?
    let insert: (_ command: String, _ run: Bool) -> Void
    /// "Shell Integration Settings…" in the empty state.
    let openSettings: (() -> Void)?
}

struct SessionHistoryButton: View {
    let context: SessionHistoryContext
    @State private var open = false
    @State private var hovering = false

    var body: some View {
        // Text + arrow (owner decision, 2026-10-24: an arrow alone does not show what it is). Called "Command History", not "Run History":
        // "Run" would be confused with the sidebar's "Runbook", which holds saved commands, while this is every command typed in the shell.
        Button { open.toggle() } label: {
            HStack(spacing: 4) {
                Text(L10n.tr("Command History", comment: "Block title bar history button"))
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(hovering || open ? IMuxColor.fg : IMuxColor.fg2)
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusMenuItem)
                .fill(hovering || open ? IMuxColor.sel : .clear))
            .contentShape(Rectangle())
            .fixedSize()
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        .onHover { hovering = $0 }
        .animation(IMuxMetric.hover, value: hovering)
        .help(L10n.tr("Command History of This Session", comment: "Block title bar history button"))
        .accessibilityLabel(L10n.tr("Command History of This Session", comment: "Block title bar history button"))
        .popover(isPresented: $open, arrowEdge: .bottom) {
            SessionHistoryPanel(context: context, onClose: { open = false })
        }
    }
}

struct SessionHistoryPanel: View {
    let context: SessionHistoryContext
    let onClose: () -> Void

    @State private var entries: [SessionHistory.Entry] = []
    @State private var query = ""
    @State private var selection = 0
    @State private var now = Date()
    @FocusState private var searchFocused: Bool

    private var results: [SessionHistory.Entry] { SessionHistory.search(entries, query: query) }

    var body: some View {
        VStack(spacing: 0) {
            searchField
            IMuxSeparator(.horizontal)
            if results.isEmpty {
                emptyState
            } else {
                list
            }
            IMuxSeparator(.horizontal)
            footer
        }
        .frame(width: 460)
        .background(IMuxColor.panel)
        .onAppear {
            entries = context.load()
            now = Date()
            searchFocused = true
        }
        .onChange(of: query) { _, _ in selection = 0 }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: IMuxIcon.search)
                .font(.system(size: 12))
                .foregroundStyle(IMuxColor.fg3)
                .accessibilityHidden(true)
            TextField(L10n.tr("Search \(context.sessionName) history", comment: "Session history search field"), text: $query)
                .textFieldStyle(.plain)
                .font(IMuxMetric.ui(IMuxMetric.fontBody))
                .focused($searchFocused)
                .onKeyPress(.downArrow) { move(1); return .handled }
                .onKeyPress(.upArrow) { move(-1); return .handled }
                .onKeyPress(keys: [.return]) { press in
                    guard results.indices.contains(selection) else { return .ignored }
                    activate(results[selection], run: press.modifiers.contains(.command))
                    return .handled
                }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.offset) { index, entry in
                        row(entry, index: index)
                            .id(index)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: selection) { _, index in proxy.scrollTo(index) }
        }
    }

    /// A click selects, a double click replaces (owner decision, 2026-10-24: filling in on a single click is too easy to trigger by accident). Hover only gives a light background and does not change the selection --
    /// the selection is the row ↩ uses; if it followed the mouse, a row picked with the keyboard would be lost at the slightest touch of the mouse.
    private func row(_ entry: SessionHistory.Entry, index: Int) -> some View {
        HistoryRow(entry: entry, now: now, selected: index == selection)
            .padding(.horizontal, 4)
            .imuxHandCursor()
            .onTapGesture(count: 2) { activate(entry, run: false) }
            .simultaneousGesture(TapGesture().onEnded { selection = index })
            .help(entry.command)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { activate(entry, run: false) }
            .contextMenu {
                if context.busyCommand == nil {
                    Button(L10n.tr("Replace Current Input", comment: "Session history menu")) { activate(entry, run: false) }
                    Button(L10n.tr("Replace and Run", comment: "Session history menu")) { activate(entry, run: true) }
                    Divider()
                }
                Button(L10n.tr("Copy", comment: "Session history menu")) { copy(entry.command); onClose() }
            }
    }

    @ViewBuilder private var emptyState: some View {
        VStack(spacing: 6) {
            if entries.isEmpty {
                Image(systemName: IMuxIcon.clock)
                    .font(.system(size: 20))
                    .foregroundStyle(IMuxColor.fg3)
                    .accessibilityHidden(true)
                Text(L10n.tr("No commands recorded for this session yet", comment: "Session history empty state"))
                    .font(IMuxMetric.ui(IMuxMetric.fontBody, .medium))
                    .foregroundStyle(IMuxColor.fg)
                Text(L10n.tr("From shell hook version 4, each command run in a session is recorded for that session.", comment: "Session history empty state"))
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                    .foregroundStyle(IMuxColor.fg3)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let openSettings = context.openSettings {
                    Button(L10n.tr("Shell Integration Settings…", comment: "Session history empty state")) {
                        onClose()
                        openSettings()
                    }
                    .imuxButton(.plain)
                    .padding(.top, 4)
                }
            } else {
                Text(L10n.tr("No commands match “\(query)”", comment: "Session history search, no results"))
                    .font(IMuxMetric.ui(IMuxMetric.fontBody))
                    .foregroundStyle(IMuxColor.fg3)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if let busy = context.busyCommand {
                Image(systemName: "info.circle").accessibilityHidden(true)
                Text(L10n.tr("\(busy) is running in the foreground; choosing a command only copies it.", comment: "Session history footer"))
            } else {
                Text(L10n.tr("Double-click or ↩ to Replace Input   ⌘↩ Replace and Run   Right-click to Copy", comment: "Session history footer"))
            }
            Spacer(minLength: 0)
        }
        .font(IMuxMetric.ui(IMuxMetric.fontSmall))
        .foregroundStyle(IMuxColor.fg3)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 30)
    }

    private func move(_ step: Int) {
        guard !results.isEmpty else { return }
        selection = min(max(selection + step, 0), results.count - 1)
    }

    /// When the foreground is not a shell, filling in would land in that program (`pnpm dev`, the remote end of `ssh`), so it only copies.
    private func activate(_ entry: SessionHistory.Entry, run: Bool) {
        if context.busyCommand != nil {
            copy(entry.command)
        } else {
            context.insert(entry.command, run)
        }
        onClose()
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// One row of the history dropdown: command (monospaced, middle truncation) + relative time. Selected is a solid background, hover a lighter one.
private struct HistoryRow: View {
    let entry: SessionHistory.Entry
    let now: Date
    let selected: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Text(verbatim: SessionHistory.singleLine(entry.command))
                .font(IMuxMetric.mono(IMuxMetric.fontBody))
                .foregroundStyle(IMuxColor.fg)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if let date = entry.date {
                Text(RunbookText.relative(date, now: now))
                    .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                    .foregroundStyle(IMuxColor.fg3)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
            .fill(selected ? IMuxColor.sel : (hovering ? IMuxColor.sel.opacity(0.5) : .clear)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(IMuxMetric.hover, value: hovering)
    }
}
