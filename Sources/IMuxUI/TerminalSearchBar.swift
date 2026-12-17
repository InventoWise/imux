import AppKit
import SwiftUI

/// The terminal search field in the block title bar (owner decision, 2026-10-26), searching the focused pane (`TerminalSearch`).
/// Typing highlights all matches; ↩ next, ⇧↩ previous (jump and select); Esc clears and gives the keyboard back to the terminal; ⌘F focuses.
struct TerminalSearchField: View {
    @Bindable var search: TerminalSearch
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: IMuxIcon.search)
                .font(.system(size: 10))
                .foregroundStyle(IMuxColor.fg3)
            TextField("", text: $search.query,
                      prompt: Text(L10n.tr("Search terminal", comment: "Block title bar search placeholder"))
                          .foregroundStyle(IMuxColor.fg3))
                .textFieldStyle(.plain)
                .foregroundStyle(IMuxColor.fg)
                .focused($focused)
                .onSubmit { search.next() }
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.contains(.shift) else { return .ignored }
                    search.previous()
                    return .handled
                }
                .onExitCommand { dismiss() }
            if !search.query.isEmpty {
                Text(verbatim: countText)
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(search.total == 0 ? IMuxColor.danger : IMuxColor.fg3)
                    .fixedSize()
                IMuxIconButton("chevron.up", label: L10n.tr("Previous Match (⇧↩)", comment: "Terminal search"), size: 9,
                               color: IMuxColor.fg2) { search.previous() }
                IMuxIconButton("chevron.down", label: L10n.tr("Next Match (↩)", comment: "Terminal search"), size: 9,
                               color: IMuxColor.fg2) { search.next() }
                IMuxIconButton("xmark.circle.fill", label: L10n.tr("Clear filter", comment: "Accessibility"), size: 10,
                               color: IMuxColor.fg3) { search.query = "" }
            }
        }
        .font(IMuxMetric.mono(IMuxMetric.fontSmall))
        .padding(.horizontal, 7)
        .frame(width: 220, height: 22)
        .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow).fill(IMuxColor.field))
        .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
            .strokeBorder(focused ? IMuxColor.accentBorder : IMuxColor.sep, lineWidth: 1))
        .help(L10n.tr("Search this pane (⌘F). Return: next match, Shift-Return: previous, Esc: clear", comment: "Terminal search"))
        .onChange(of: search.focusRequest) { _, _ in focused = true }
    }

    /// "2/14"; before any jump only the total; with no match write "No Results".
    private var countText: String {
        guard search.total > 0 else { return L10n.tr("No results", comment: "Terminal search count") }
        return search.current > 0 ? "\(search.current)/\(search.total)" : String(search.total)
    }

    private func dismiss() {
        search.query = ""
        focused = false
        if let terminal = TerminalFocus.terminal(in: NSApp.keyWindow) { _ = TerminalFocus.claim(terminal) }
    }
}

/// Highlight of all matches in the visible area (the same layer as the command bands, coordinates are cells). A solid background covers the original text, then dark text is redrawn per cell --
/// a semi-transparent background laid over the text makes light text on yellow nearly unreadable in dark mode (owner decision, 2026-10-26: not conspicuous enough, try dark mode).
/// The current one turns orange. Text is drawn cell by cell, not laid out as a whole: widths align with SwiftTerm's cells and do not drift more and more.
struct TerminalSearchOverlay: View {
    let search: TerminalSearch
    let cell: CGSize

    var body: some View { TerminalSearchHitsView(hits: search.hits, cell: cell) }
}

/// Only draws: given the matches of the visible area, draw the highlight (offline rendering for checking light / dark also uses it).
struct TerminalSearchHitsView: View {
    let hits: [TerminalSearchHit]
    let cell: CGSize

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(hits.enumerated()), id: \.offset) { _, hit in
                hitView(hit)
                    .offset(x: CGFloat(hit.col) * cell.width, y: CGFloat(hit.row) * cell.height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func hitView(_ hit: TerminalSearchHit) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(hit.isCurrent ? IMuxColor.searchCurrent : IMuxColor.searchHit)
            RoundedRectangle(cornerRadius: 2)
                .strokeBorder(IMuxColor.searchHitBorder, lineWidth: 1)
            ForEach(Array(hit.glyphs.enumerated()), id: \.offset) { _, glyph in
                Text(verbatim: glyph.text)
                    .font(Font(TerminalFont.normal))
                    .foregroundStyle(IMuxColor.searchHitText)
                    .fixedSize()
                    .frame(width: CGFloat(glyph.width) * cell.width, height: cell.height)
                    .offset(x: CGFloat(glyph.col - hit.col) * cell.width)
            }
        }
        .frame(width: CGFloat(hit.width) * cell.width, height: cell.height, alignment: .topLeading)
    }
}
