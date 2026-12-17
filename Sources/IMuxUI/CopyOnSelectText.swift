import AppKit
import SwiftUI

/// Read-only text that is selectable and **copies on selection** (the directory and command in port details; owner decision, 2026-10-16).
///
/// SwiftUI's `.textSelection(.enabled)` cannot see selection changes and cannot do "copy on release", so a read-only
/// `NSTextView` is used: in AppKit `mouseDown` keeps tracking the drag selection until release before returning, and by then the selection is final,
/// and if there is a selection it writes the pasteboard (the same as copy on select in the terminal). Right-click is still the system text menu (look up, copy, services…).
struct CopyOnSelectText: View {
    let text: String
    var maxLines = 1
    var truncation: NSLineBreakMode = .byTruncatingTail
    let onCopy: (String) -> Void

    /// An NSView has no text baseline, so `firstTextBaseline` alignment in Grid / HStack treats it as the bottom edge — the "Directory" and "Command"
    /// labels on the left are then offset by half a line (user screenshot, 2026-10-17). Supply a baseline: with `textContainerInset` 0
    /// the first line's baseline is the font ascender from the top.
    var body: some View {
        Representable(text: text, maxLines: maxLines, truncation: truncation, onCopy: onCopy)
            .alignmentGuide(.firstTextBaseline) { _ in Representable.font.ascender }
            .alignmentGuide(.lastTextBaseline) { d in d.height + Representable.font.descender }
    }
}

private struct Representable: NSViewRepresentable {
    let text: String
    var maxLines = 1
    /// From which end to truncate when one line cannot hold it: paths truncate the head (the trailing project name is the most useful), commands truncate the tail.
    var truncation: NSLineBreakMode = .byTruncatingTail
    /// The receipt after copying ("Copied: …").
    let onCopy: (String) -> Void

    static let font = NSFont.monospacedSystemFont(ofSize: IMuxMetric.fontSmall, weight: .regular)

    func makeNSView(context: Context) -> TextView {
        let view = TextView()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isRichText = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.font = Self.font
        view.textColor = NSColor(IMuxColor.fg)
        return view
    }

    func updateNSView(_ view: TextView, context: Context) {
        view.onCopy = onCopy
        view.textContainer?.maximumNumberOfLines = maxLines
        view.textContainer?.lineBreakMode = truncation
        if view.string != text { view.string = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: TextView, context: Context) -> CGSize? {
        guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
        let width = proposal.width ?? 10_000
        container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        // The width is only as wide as the text actually takes: the "Open in Finder" icon follows right after the directory and must not be stretched to the far right.
        return CGSize(width: min(width, ceil(used.width) + 1),
                      height: ceil(max(used.height, Self.font.boundingRectForFont.height)))
    }

    final class TextView: NSTextView {
        var onCopy: (String) -> Void = { _ in }

        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)   // tracks the drag selection, returns only on release
            let range = selectedRange()
            guard range.length > 0, let swiftRange = Range(range, in: string) else { return }
            let selected = String(string[swiftRange])
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(selected, forType: .string)
            onCopy(selected)
        }
    }
}
