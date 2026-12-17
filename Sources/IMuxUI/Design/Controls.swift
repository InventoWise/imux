import AppKit
import SwiftUI

// MARK: - Hand cursor

/// The hand-cursor region, hung on the background of a clickable target.
///
/// **Uses an AppKit cursor rect, not `onHover` + `NSCursor` push/pop**: push/pop
/// is a stack requiring strict pairing, while a target can vanish at any moment during hover (a tab's ✕ is removed when hover ends,
/// the tab itself is deleted), and after the stack gets unbalanced the hand cursor stays stuck. Cursor rects are managed by the window,
/// and nesting (a ✕ inside a tab pill), leaving and vanishing are all cleaned up by AppKit itself.
private final class HandCursorView: NSView {
    var isCursorEnabled = true {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    override func resetCursorRects() {
        if isCursorEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    // Only governs the cursor, touches no events — it must never swallow clicks on the SwiftUI content laid over it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct HandCursorArea: NSViewRepresentable {
    let enabled: Bool

    func makeNSView(context: Context) -> HandCursorView { HandCursorView() }

    func updateNSView(_ view: HandCursorView, context: Context) {
        view.isCursorEnabled = enabled
    }
}

extension View {
    /// The uniform mouse shape for clickable targets: the hand.
    ///
    /// `enabled: false` is for the disabled state — a disabled button cannot be clicked, and a hand cursor would be lying.
    /// SwiftUI's `.disabled` does not reach here, so the caller must pass the same condition in itself.
    ///
    /// From macOS 15 it uses SwiftUI's own `pointerStyle(.link)`: from then on SwiftUI takes over the cursor inside the host view,
    /// and the AppKit cursor rect embedded in it (`HandCursorArea`) is covered by it (owner report on macOS 26, 2026-10-26: not a single hand cursor appeared;
    /// the cause is inferred; what counts is that the hand appeared after switching to `pointerStyle`).
    /// macOS 14 has no `pointerStyle` and still uses the cursor rect.
    @ViewBuilder
    public func imuxHandCursor(_ enabled: Bool = true) -> some View {
        if #available(macOS 15, *) {
            pointerStyle(enabled ? .link : nil)
        } else {
            handCursorArea(enabled)
        }
    }

    /// The hand cursor on macOS 14: an AppKit cursor rect (`HandCursorTests` pins its two constraints).
    func handCursorArea(_ enabled: Bool = true) -> some View {
        background(HandCursorArea(enabled: enabled))
    }
}

/// The design spec's button style table (reused by the port panel and the message bar). Font size uniformly 11pt, corner radius 5pt, no wrapping.
public enum IMuxButtonKind: Equatable, Sendable {
    /// Primary action: accent outline + light fill
    case accent
    /// Ordinary action / "half-step" action (fills in without Enter)
    case plain
    /// The **first step** of a dangerous action — deliberately an outline rather than a solid fill
    case danger
    /// The confirm step of a dangerous action — the only solid red, and **never the default focus**
    case dangerSolid
    /// Cancel: plain text, no border
    case cancel
}

/// The button style implemented to the spec.
///
/// The hover state was **added**: the design spec's "known to-do" says "buttons in the port panel lack a hover state definition;
/// add it at landing following the target environment's button convention". The macOS convention is to deepen the fill one step without changing size —
/// changing size would make adjacent buttons shift along with it, and the target would run away before the mouse even clicked.
public struct IMuxButtonStyle: ButtonStyle {
    let kind: IMuxButtonKind
    @State private var hovering = false

    public init(_ kind: IMuxButtonKind) { self.kind = kind }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(IMuxMetric.ui(IMuxMetric.fontSmall, weight))
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, kind == .dangerSolid ? 9 : 8)
            .padding(.vertical, 2)
            .background {
                // Hover: layer a deepened tint on top of the fill (owner decision, 2026-10-22: every button needs hover).
                // Originally only `.cancel` had a hover state, and the primary and ordinary buttons did not move at all on hover, looking unclickable.
                RoundedRectangle(cornerRadius: IMuxMetric.radiusRow).fill(background)
                    .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow).fill(hoverTint)
                        .opacity(hovering ? 1 : 0))
            }
            .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
                .strokeBorder(border, lineWidth: border == .clear ? 0 : 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .onHover { hovering = $0 }
            .animation(IMuxMetric.hover, value: hovering)
            .imuxHandCursor()
    }

    private var weight: Font.Weight {
        switch kind {
        case .accent, .danger: .medium
        case .dangerSolid: .semibold
        case .plain, .cancel: .regular
        }
    }

    private var foreground: Color {
        switch kind {
        case .accent: IMuxColor.accent
        case .plain: IMuxColor.fg
        case .danger: IMuxColor.danger
        case .dangerSolid: .white
        case .cancel: hovering ? IMuxColor.fg : IMuxColor.fg2
        }
    }

    private var background: Color {
        switch kind {
        case .accent: IMuxColor.accentBg
        case .plain: IMuxColor.btn
        case .danger: IMuxColor.dangerBg
        case .dangerSolid: IMuxColor.dangerFill
        case .cancel: hovering ? IMuxColor.sel : .clear
        }
    }

    /// The layer overlaid on the fill while hovering. `.cancel`'s hover is already written into `background`, so it is not layered again here.
    private var hoverTint: Color {
        switch kind {
        case .accent: IMuxColor.accentBg
        case .plain: IMuxColor.tabHover
        case .danger: IMuxColor.dangerBg
        case .dangerSolid: Color.black.opacity(0.12)
        case .cancel: .clear
        }
    }

    private var border: Color {
        switch kind {
        case .accent: IMuxColor.accentBorder
        case .plain: IMuxColor.sep
        case .danger: IMuxColor.dangerBorder
        case .dangerSolid: IMuxColor.dangerFill
        case .cancel: .clear
        }
    }
}

extension View {
    public func imuxButton(_ kind: IMuxButtonKind) -> some View {
        buttonStyle(IMuxButtonStyle(kind))
    }
}

/// The "half-step" button: carries a small rectangle on the left, meaning "fill into the command line but **do not press Enter**".
///
/// This visual distinction is one of the design invariants — the user needs to see the command clearly before it actually runs.
public struct HalfStepButton: View {
    let title: String
    let action: () -> Void

    public init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2)
                    .strokeBorder(IMuxColor.fg2, lineWidth: 1)
                    .frame(width: 11, height: 8)
                    .opacity(0.6)
                Text(title)
            }
        }
        .imuxButton(.plain)
        .accessibilityHint(L10n.tr("Fills in the command line without pressing Return", comment: "Half-step button"))
    }
}

/// Copy link: after a click a checkmark appears in front, the whole item turns accent, and it falls back after 5 seconds.
///
/// "Nothing changed after the click" is the most common failure impression of a copy button — the clipboard is invisible,
/// and without a receipt the user clicks again. The 5 seconds was set by the design spec.
public struct CopyLink: View {
    let title: String
    let payload: String
    /// The icon before the title when not copied; nil places none. After copying it is swapped for a checkmark.
    var symbol: String?
    /// The receipt written to the footer after copying completes.
    var onCopied: (String) -> Void

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    public init(_ title: String, payload: String, symbol: String? = nil, onCopied: @escaping (String) -> Void) {
        self.title = title
        self.payload = payload
        self.symbol = symbol
        self.onCopied = onCopied
    }

    public var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(payload, forType: .string)
            onCopied(L10n.tr("Copied: \(payload)", comment: "Notice"))
            copied = true
            resetTask?.cancel()
            resetTask = Task {
                try? await Task.sleep(for: IMuxMetric.copiedHold)
                guard !Task.isCancelled else { return }
                copied = false
            }
        } label: {
            HStack(spacing: 5) {
                if copied {
                    Image(systemName: IMuxIcon.check).font(.system(size: 9, weight: .bold))
                } else if let symbol {
                    Image(systemName: symbol).font(.system(size: 10))
                }
                Text(title)
            }
        }
        .imuxButton(.cancel)
        .foregroundStyle(copied ? IMuxColor.accent : IMuxColor.fg2)
        .onDisappear { resetTask?.cancel() }
        .accessibilityLabel(copied ? L10n.tr("\(title), copied", comment: "Copy button, accessibility") : title)
    }
}

/// A piece of text that copies on click (the command and directory in the Runbook details; owner decision, 2026-10-22): it looks like body text, with no fill or border;
/// on hover a light fill is laid under it and a copy icon appears at the end, showing it is clickable; clicking writes the pasteboard, the icon becomes a checkmark and the fill turns accent, and it falls back after 1.5 seconds.
///
/// Unlike the port details' `CopyOnSelectText` (copy on drag-select): here what is wanted is "one click copies the whole piece", so a long command need not be dragged.
/// There is 6pt of inner padding on each side; in a key-value grid use `.padding(.leading, -6)` to align the text with the other values.
///
/// `pinsLastPathComponent`: the last path component is always shown in full, with the ellipsis only in the middle of the parent path (owner decision, 2026-10-24).
/// Truncating the head would lose `~/Projects`, truncating the tail would lose the repo name; the last component is usually the repo name and the one that can least be lost.
public struct CopyableText: View {
    let text: String
    let payload: String
    var monospaced: Bool
    /// nil = no line limit (long commands wrap).
    var maxLines: Int?
    var truncation: Text.TruncationMode
    var fontSize: CGFloat
    var color: Color
    var pinsLastPathComponent: Bool

    @State private var hovering = false
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    public init(_ text: String, payload: String? = nil, monospaced: Bool = true, maxLines: Int? = 1,
                truncation: Text.TruncationMode = .tail, fontSize: CGFloat = IMuxMetric.fontBody,
                color: Color = IMuxColor.fg, pinsLastPathComponent: Bool = false) {
        self.text = text
        self.payload = payload ?? text
        self.monospaced = monospaced
        self.maxLines = maxLines
        self.truncation = truncation
        self.fontSize = fontSize
        self.color = color
        self.pinsLastPathComponent = pinsLastPathComponent
    }

    public var body: some View {
        Button(action: copy) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                label
                    .font(monospaced ? IMuxMetric.mono(fontSize) : IMuxMetric.ui(fontSize))
                    .foregroundStyle(color)
                Image(systemName: copied ? IMuxIcon.check : "doc.on.doc")
                    .font(.system(size: 10, weight: copied ? .bold : .regular))
                    .foregroundStyle(copied ? IMuxColor.accent : IMuxColor.fg3)
                    .opacity(hovering || copied ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
                .fill(copied ? IMuxColor.accentBg : (hovering ? IMuxColor.sel : .clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .imuxHandCursor()
        .onHover { hovering = $0 }
        .animation(IMuxMetric.hover, value: hovering)
        .animation(IMuxMetric.hover, value: copied)
        .onDisappear { resetTask?.cancel() }
        .help(copied ? L10n.tr("Copied", comment: "Copy bubble") : L10n.tr("Click to copy", comment: "Copyable text"))
        .accessibilityLabel(text)
        .accessibilityHint(L10n.tr("Click to copy", comment: "Copyable text"))
    }

    @ViewBuilder private var label: some View {
        if pinsLastPathComponent, let split = Self.splitPath(text) {
            HStack(spacing: 0) {
                Text(verbatim: split.parent).lineLimit(1).truncationMode(.middle)
                Text(verbatim: split.last).lineLimit(1).fixedSize()
            }
        } else {
            Text(verbatim: text)
                .multilineTextAlignment(.leading)
                .lineLimit(maxLines)
                .truncationMode(truncation)
                // With multiple lines it must expand vertically, otherwise inside a VStack it may be squeezed into one line.
                .fixedSize(horizontal: false, vertical: maxLines != 1)
        }
    }

    /// `~/a/b/repo` → (`~/a/b/`, `repo`); nil when there is no parent (`~`, `/`, `repo`), shown as plain text.
    static func splitPath(_ path: String) -> (parent: String, last: String)? {
        guard let slash = path.lastIndex(of: "/"), path.index(after: slash) < path.endIndex else { return nil }
        let cut = path.index(after: slash)
        return (String(path[..<cut]), String(path[cut...]))
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(payload, forType: .string)
        copied = true
        resetTask?.cancel()
        resetTask = Task {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// A small label shared by the ownership chip and others.
///
/// `certainty` decides the **shape**: `nil` = solid border (verified); non-nil = dashed border + large corner radius
/// (unknown). This is where the design spec's "distinguish state by shape, not only by color" lands on the chip.
public struct IMuxChip<Leading: View>: View {
    let text: String
    let dashed: Bool
    let tint: Color
    let fill: Color
    let stroke: Color
    @ViewBuilder let leading: () -> Leading

    public init(text: String, dashed: Bool = false,
                tint: Color = IMuxColor.fg2,
                fill: Color = IMuxColor.field,
                stroke: Color = IMuxColor.sep,
                @ViewBuilder leading: @escaping () -> Leading) {
        self.text = text
        self.dashed = dashed
        self.tint = tint
        self.fill = fill
        self.stroke = stroke
        self.leading = leading
    }

    public var body: some View {
        HStack(spacing: 6) {
            leading()
            Text(text)
                .font(IMuxMetric.mono(IMuxMetric.fontMeta))
                .foregroundStyle(tint)
        }
        .padding(.leading, 5)
        .padding(.trailing, 8)
        .padding(.vertical, 1)
        .background(RoundedRectangle(cornerRadius: dashed ? 999 : 3).fill(fill))
        .overlay(RoundedRectangle(cornerRadius: dashed ? 999 : 3)
            .strokeBorder(stroke, style: StrokeStyle(lineWidth: 1,
                                                     dash: dashed ? [2, 2] : [])))
        .fixedSize()
    }
}

/// The design spec's input field: `--field` fill, 1pt `--sep` border, and on focus a 3pt outward `--focus` halo.
///
/// The focus halo **cannot be dropped**: it is the only thing that lets a keyboard user see "where am I now", and the system default
/// focus ring often blurs into the background on a custom-drawn palette.
public struct IMuxField: View {
    let placeholder: String
    @Binding var text: String
    var width: CGFloat = 100
    var onSubmit: () -> Void = {}

    @FocusState private var focused: Bool

    public init(_ placeholder: String, text: Binding<String>, width: CGFloat = 100,
                onSubmit: @escaping () -> Void = {}) {
        self.placeholder = placeholder
        self._text = text
        self.width = width
        self.onSubmit = onSubmit
    }

    public var body: some View {
        TextField("", text: $text, prompt: Text(placeholder)
            .font(IMuxMetric.mono(IMuxMetric.fontTerm))
            .foregroundStyle(IMuxColor.fg3))
            .textFieldStyle(.plain)
            .font(IMuxMetric.mono(IMuxMetric.fontTerm))
            .foregroundStyle(IMuxColor.fg)
            .focused($focused)
            .onSubmit(onSubmit)
            .padding(.horizontal, 7)
            .frame(width: width, height: 20)
            .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
                .fill(IMuxColor.field))
            .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
                .strokeBorder(IMuxColor.sep, lineWidth: 1))
            .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
                .strokeBorder(IMuxColor.focusRing, lineWidth: focused ? 3 : 0)
                .padding(-2))
            .accessibilityLabel(placeholder)
    }
}
