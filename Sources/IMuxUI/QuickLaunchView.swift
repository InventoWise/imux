import AppKit
import CommandBook
import SwiftUI

/// ⇧⌘K quick launch (spec §8.2): **make sure a command is running**. Shape follows the original ⌘K jump panel (removed 2026-10-28):
/// scrim + top-aligned panel + search field + columned results + footer.
struct QuickLaunchView: View {
    @Bindable var model: QuickLaunchModel
    let coordinator: CommandBookCoordinator

    @FocusState private var fieldFocused: Bool
    /// The results area is **at most** 352, not always 352: with few results the panel shrinks, leaving no big blank area.
    @State private var contentHeight: CGFloat = 0
    @State private var pinMonitor: Any?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .top) {
            // Scrim: one click closes it. Does not intercept the keyboard -- the panel's own input field still needs to receive characters.
            IMuxColor.dim
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { coordinator.closeQuickLaunch() }
            panel
                .frame(width: 640)
                .padding(.top, 96)
                // No scaling when the system has "Reduce Motion" on (spec §8.5).
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
        }
        .onExitCommand { coordinator.closeQuickLaunch() }
        .onKeyPress(.upArrow) { model.move(-1); return .handled }
        .onKeyPress(.downArrow) { model.move(1); return .handled }
        .onAppear {
            fieldFocused = true
            installPinMonitor()
        }
        .onDisappear(perform: removePinMonitor)
    }

    private var panel: some View {
        VStack(spacing: 0) {
            searchRow
            IMuxSeparator(.horizontal)
            results
            IMuxSeparator(.horizontal)
            footer
        }
        .background(IMuxColor.panel)
        .clipShape(RoundedRectangle(cornerRadius: IMuxMetric.radiusOverlay))
        .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusOverlay)
            .strokeBorder(IMuxColor.menuBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.38), radius: 35, y: 30)
    }

    private var searchRow: some View {
        HStack(spacing: 10) {
            Image(systemName: IMuxIcon.search)
                .font(.system(size: 15))
                .foregroundStyle(IMuxColor.fg3)
                .accessibilityHidden(true)
            TextField("", text: $model.query, prompt: Text(L10n.tr("Filter Commands…", comment: "Quick launch field placeholder"))
                .font(IMuxMetric.ui(IMuxMetric.fontSearch))
                .foregroundStyle(IMuxColor.fg3))
                .textFieldStyle(.plain)
                .font(IMuxMetric.ui(IMuxMetric.fontSearch))
                .foregroundStyle(IMuxColor.fg)
                .focused($fieldFocused)
                // Return goes through this one place only: with another `onKeyPress(.return)` attached, both could receive it and the command would run twice.
                .onSubmit(activateSelection)
                .accessibilityLabel(L10n.tr("Filter commands", comment: "Accessibility"))
            Text(verbatim: "⇧⌘K")
                .font(IMuxMetric.mono(IMuxMetric.fontSmall))
                .foregroundStyle(IMuxColor.fg3)
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    @ViewBuilder
    private var results: some View {
        let sections = model.sections
        if sections.isEmpty {
            emptyState
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(sections) { section in
                            sectionHeader(section.title)
                            ForEach(section.rows) { row in
                                QuickLaunchRow(row: row, selected: row.id == model.selectedRow?.id,
                                               coordinator: coordinator)
                                    .id(row.id)
                                    .imuxHandCursor()
                                    .onTapGesture { activate(row) }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    .background(GeometryReader { geometry in
                        Color.clear.preference(key: QuickLaunchHeightKey.self, value: geometry.size.height)
                    })
                }
                .frame(height: min(contentHeight, 352))
                .onPreferenceChange(QuickLaunchHeightKey.self) { height in
                    MainActor.assumeIsolated { contentHeight = height }
                }
                .onChange(of: model.selection) { _, _ in
                    if let id = model.selectedRow?.id { proxy.scrollTo(id) }
                }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(verbatim: title)
            .font(IMuxMetric.ui(IMuxMetric.fontMicro, .semibold))
            .kerning(0.4)
            .foregroundStyle(IMuxColor.fg3)
            .padding(.horizontal, 16)
            .padding(.top, 6).padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    /// Two empty states, each giving a next step (spec §8.2).
    private var emptyState: some View {
        VStack(spacing: 10) {
            if model.isBookEmpty {
                Text(L10n.tr("No commands recorded yet. Commands that run in iMux for more than 30 seconds appear here automatically.", comment: "Quick launch empty"))
                Button(L10n.tr("Add Manually…", comment: "Quick launch empty")) { coordinator.presentAdd() }.imuxButton(.accent)
            } else {
                Text(L10n.tr("No commands match “\(model.trimmedQuery)”", comment: "Command panel search"))
                Button(L10n.tr("Add “\(model.trimmedQuery)” as a Command…", comment: "Command panel search")) {
                    coordinator.presentAdd(prefill: model.trimmedQuery)
                }
                .imuxButton(.accent)
            }
        }
        .font(IMuxMetric.ui(IMuxMetric.fontBody))
        .foregroundStyle(IMuxColor.fg2)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 22)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text(verbatim: model.footer)
            Spacer(minLength: 8)
            Button(L10n.tr("Add Command…", comment: "Command panel menu")) { coordinator.presentAdd(prefill: model.trimmedQuery) }
                .imuxButton(.plain)
            // Moving from "make sure it is running" to "manage": close the overlay, the main area switches to the runbook (the "Manage…" of the spec §8.2 footer).
            Button(L10n.tr("Manage…", comment: "Quick launch footer button")) { coordinator.showRunbook() }
            .imuxButton(.plain)
        }
        .font(IMuxMetric.ui(IMuxMetric.fontSmall))
        .foregroundStyle(IMuxColor.fg3)
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(IMuxColor.footer)
    }

    private func activateSelection() {
        guard let row = model.selectedRow else { return }
        activate(row)
    }

    /// Only recognizes this one current overlay, and closes it **synchronously**: Return and a click may arrive back to back, and the one arriving after closing
    /// is blocked at the guard, so the command does not run twice.
    private func activate(_ row: CommandCatalog.Row) {
        guard coordinator.quickLaunch === model else { return }
        coordinator.closeQuickLaunch()
        Task { await coordinator.perform(row.action, entryID: row.id) }
    }

    /// ⌘P pin / unpin. With focus in the search field, intercepted by a local monitor (same approach as `ContentView.installPaneShortcutMonitor`),
    /// removed when the overlay closes.
    private func installPinMonitor() {
        guard pinMonitor == nil else { return }
        pinMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard QuickLaunchModel.isPinToggle(modifiers: event.modifierFlags,
                                               characters: event.charactersIgnoringModifiers) else { return event }
            coordinator.togglePinSelection()
            return nil
        }
    }

    private func removePinMonitor() {
        if let pinMonitor { NSEvent.removeMonitor(pinMonitor) }
        pinMonitor = nil
    }
}

/// One row (spec §8.2): icon, command (monospaced, tail truncation), project name, status, "..." menu. The whole row merges into one accessibility element.
struct QuickLaunchRow: View {
    let row: CommandCatalog.Row
    let selected: Bool
    let coordinator: CommandBookCoordinator

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: row.isPinned ? IMuxIcon.pin : IMuxIcon.clock)
                .font(.system(size: 11))
                .foregroundStyle(selected ? .white : IMuxColor.fg3)
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(verbatim: row.entry.command)
                .font(IMuxMetric.mono(IMuxMetric.fontRow))
                .foregroundStyle(selected ? .white : IMuxColor.fg)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: row.project)
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                .foregroundStyle(selected ? .white.opacity(0.9) : IMuxColor.fg2)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 140, alignment: .trailing)
            QuickLaunchStatus(status: row.status, selected: selected)
            Menu {
                CommandRowMenu(row: row, coordinator: coordinator)
            } label: {
                Image(systemName: IMuxIcon.more)
                    .foregroundStyle(selected ? .white : IMuxColor.fg2)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L10n.tr("More Actions", comment: "Block title bar menu"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? IMuxColor.accent : .clear))
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .contextMenu { CommandRowMenu(row: row, coordinator: coordinator) }
        .help(Self.helpText(row))   // truncated text must be viewable in full (spec §8.5)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.accessibilityText(row))
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction(named: row.isPinned ? L10n.tr("Unpin", comment: "Command action") : L10n.tr("Pin", comment: "Command action")) { coordinator.togglePin(row.id) }
        .accessibilityAction(named: L10n.tr("Edit", comment: "Accessibility action")) { coordinator.presentEditor(entryID: row.id) }
    }

    static func helpText(_ row: CommandCatalog.Row) -> String {
        let entry = row.entry
        let first = entry.firstSeenAt.formatted(date: .abbreviated, time: .shortened)
        let runs = entry.runCount == 0
            ? L10n.tr("Never run", comment: "Quick launch tooltip")
            : L10n.tr("Ran \(entry.runCount) times, last at \(entry.lastSeenAt.formatted(date: .abbreviated, time: .shortened))", comment: "Quick launch tooltip")
        let note = entry.note.map { "\n\n\($0)" } ?? ""
        return "\(entry.command)\n\(entry.cwd)\n" + L10n.tr("First recorded \(first)", comment: "Quick launch tooltip") + "\n\(runs)" + note
    }

    static func accessibilityText(_ row: CommandCatalog.Row) -> String {
        var parts = [row.entry.command, row.project]
        switch row.status {
        case .runningInTmux, .runningExternally: parts.append(L10n.tr("Running", comment: "Command status"))
        case .needsCompletion: parts.append(L10n.tr("Needs completing", comment: "Command status: has redacted parts to fill in"))
        case .idle: break
        }
        if row.isPinned { parts.append(L10n.tr("Pinned", comment: "Command status")) }
        return parts.joined(separator: L10n.tr(", ", comment: "Separator between file names in a list"))
    }
}

/// Status: green dot + text, not color alone (spec §8.5).
struct QuickLaunchStatus: View {
    let status: CommandCatalog.Status
    let selected: Bool

    var body: some View {
        switch status {
        case .idle:
            EmptyView()
        case .runningInTmux:
            running(L10n.tr("Running", comment: "Command status"))
        case .runningExternally(let terminal):
            running(terminal.map { name in L10n.tr("Running in \(name)", comment: "Command status; argument is a terminal app") }
                    ?? L10n.tr("Running in another terminal", comment: "Command status"))
        case .needsCompletion:
            Label(L10n.tr("Needs completing", comment: "Command status: has redacted parts to fill in"), systemImage: IMuxIcon.warning)
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                .foregroundStyle(selected ? .white : IMuxColor.warn)
        }
    }

    private func running(_ text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(IMuxColor.running).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(text)
                .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                .foregroundStyle(selected ? .white : IMuxColor.fg2)
        }
    }
}

/// Height of the results area content, see `QuickLaunchView.contentHeight`.
private struct QuickLaunchHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
