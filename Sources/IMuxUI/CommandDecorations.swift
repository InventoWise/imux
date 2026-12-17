import AppKit
import SwiftUI

// Command decorations on the terminal: the status strip (spec 2026-10-16-imux-command-gutter-design.md) and
// the command bands and the pinned top row (spec 2026-10-16-imux-command-bands-design.md).
// The data is all computed in one pass by `CommandMarks.recompute`; this file only draws.

/// One command band: starting at `row` in the visible area, spanning `span` rows (the first prompt row + wrapped / multi-line prompt rows).
struct CommandBand: Equatable, Identifiable {
    let row: Int
    let span: Int
    /// The owning command failed (non-zero exit code, except interrupt codes): the band turns light red.
    let failed: Bool
    var id: Int { row }
}

/// The pinned top row: when the prompt row scrolls out of the visible area, which command the first output row belongs to.
struct StickyCommand: Equatable {
    let text: String
    /// nil when there is no record (this episode did not watch it run); no status is drawn.
    let kind: GutterMark.Kind?
    /// "Exit code 1 · took 2.3 s", the same as the status strip's hover text.
    let detail: String
}

/// One glyph of the status strip: a gray dot for success, a red bar for failure, an accent-colored dot while running. The pinned row reuses it on its left side.
struct GutterGlyph: View {
    let kind: GutterMark.Kind

    var body: some View {
        switch kind {
        case .failure:
            // The bar is inset 2pt top and bottom: leaving a gap between two adjacent failed commands so they read as two.
            RoundedRectangle(cornerRadius: 1.5)
                .fill(IMuxColor.danger)
                .frame(width: 3)
                .padding(.vertical, 2)
        case .success:
            Circle().fill(IMuxColor.fg3).frame(width: 5, height: 5)
        case .running:
            Circle().fill(IMuxColor.accent).frame(width: 6, height: 6)
        }
    }
}

/// A column of command marks in the left margin (gutter spec §3.2). Success = gray dot, failure = red bar (running through to the end of the output),
/// running = accent-colored dot; hovering gives the exit code and duration.
struct CommandGutter: View {
    let marks: CommandMarks
    let cellHeight: CGFloat
    static let width: CGFloat = 10

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(marks.visible) { mark in
                GutterGlyph(kind: mark.kind)
                    .frame(width: Self.width, height: cellHeight * CGFloat(mark.span))
                    .contentShape(Rectangle())
                    .help(mark.tooltip)
                    .offset(y: cellHeight * CGFloat(mark.row))
            }
        }
        .frame(width: Self.width, alignment: .topLeading)
        .accessibilityHidden(true)
    }
}

/// Command bands (bands spec §3.2). Laid over the terminal text, not taking clicks.
///
/// Background color only: tried darkening the prompt (mixing 45% into the base color) and a divider line on the band's top edge; the user found the prompt hard to read and the top line superfluous
/// (2026-10-16), and both were removed.
///
/// The coordinate origin is the terminal's column 0 left edge moved further left by `bleed`: a leftmost-column pane lets the band extend into the left margin,
/// and the status strip's dot lands on the band.
struct CommandBandsOverlay: View {
    let marks: CommandMarks
    let cell: CGSize
    let bleed: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(marks.bands) { band in
                Rectangle()
                    .fill(band.failed ? IMuxColor.cmdBandFailed : IMuxColor.cmdBand)
                    .frame(maxWidth: .infinity)
                    .frame(height: cell.height * CGFloat(band.span))
                    .offset(y: cell.height * CGFloat(band.row))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The pinned top command row (bands spec §4.2): it looks like that command band is "stuck" to the top of the terminal.
struct StickyCommandBar: View {
    let sticky: StickyCommand
    let cell: CGSize
    /// Same as `CommandBandsOverlay.bleed`. When there is room for one status-strip column, the status glyph lands on that column.
    let bleed: CGFloat
    /// The height extending into the margin above the terminal area (only the topmost row's pane has it). The bar is thus taller than one row, with content vertically centered in it,
    /// leaving a little breathing room above and below; the bar's bottom edge is still at the first row's bottom edge, not pressing on the second row.
    var topInset: CGFloat = 0
    @Environment(\.displayScale) private var displayScale

    private var gutterFits: Bool { bleed >= CommandGutter.width + 2 }

    var body: some View {
        HStack(spacing: 0) {
            if gutterFits {
                Group {
                    if let kind = sticky.kind { GutterGlyph(kind: kind) } else { Color.clear }
                }
                .frame(width: CommandGutter.width)
                .padding(.leading, bleed - CommandGutter.width - 2)
                .padding(.trailing, 2)
            } else {
                Color.clear.frame(width: bleed)
            }
            Text(sticky.text)
                .font(.system(size: TerminalFont.size, weight: .semibold, design: .monospaced))
                .foregroundStyle(IMuxColor.termFg)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 12)
            if !sticky.detail.isEmpty {
                Text(sticky.detail)
                    .font(.system(size: 11))
                    .monospacedDigit()   // the duration does not jitter left and right as it ticks
                    .foregroundStyle(IMuxColor.fg3)
                    .lineLimit(1)
            }
        }
        .padding(.trailing, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: cell.height + topInset)
        // Opaque background, otherwise the output row beneath shows through; then layer the band's color on top so it looks the same as a command band in the body text.
        .background(sticky.kind == .failure ? IMuxColor.cmdBandFailed : IMuxColor.cmdBand)
        .background(IMuxColor.bgBlock)
        .overlay(alignment: .bottom) {
            Rectangle().fill(IMuxColor.sep).frame(height: 1 / max(displayScale, 1))
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}
