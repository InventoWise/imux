import AppKit
import SwiftUI

/// The session name at the top of the main area (after the title in the right pane of the Claude desktop app): plain text normally; on hover the cursor becomes an I-beam and
/// "Rename" pops up at once, a click turns it into an input field (width stretches with the text) to rename in place. Return commits, Esc or focus loss cancels.
///
/// The rename guard is the same as the sidebar's in-row rename (`SessionSidebar.beginEditing`): during editing
/// `TerminalFocus.beginRenaming`, the terminal must not grab the keyboard (it would grab focus when an episode rebuild lands);
/// released at the end; commit / Esc give the keyboard back to the terminal, and a focus-loss cancel does not (the user clicked elsewhere).
struct SessionTitleField: View {
    let sessionID: String
    let name: String
    let onRename: (String) -> Void

    @State private var editing = false
    @State private var draft = ""
    @State private var hovered = false
    @State private var guardedWindow: NSWindow?
    @FocusState private var focused: Bool

    private var font: Font { IMuxMetric.ui(14, .semibold) }

    var body: some View {
        if editing {
            // The input field stretches with the text: an invisible copy of the text in the same font props up the width, and the input field is overlaid on it.
            Text(verbatim: draft.isEmpty ? " " : draft)
                .font(font)
                .lineLimit(1)
                .opacity(0)
                .overlay {
                    TextField("", text: $draft)
                        .textFieldStyle(.plain)
                        .font(font)
                        .foregroundStyle(IMuxColor.fg)
                        .focused($focused)
                        .onSubmit(commit)
                        // Esc: the field editor goes through cancelOperation:, both are hooked up (same as the sidebar).
                        .onKeyPress(.escape) { end(restoreTerminalFocus: true); return .handled }
                        .onExitCommand { end(restoreTerminalFocus: true) }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .frame(minWidth: 40, alignment: .leading)
                .fixedSize()
                .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow).fill(IMuxColor.field))
                .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
                    .strokeBorder(IMuxColor.focusRing, lineWidth: 1))
                .onChange(of: focused) { _, now in if !now && editing { end(restoreTerminalFocus: false) } }
                .onDisappear { if editing { end(restoreTerminalFocus: false) } }
                .onAppear {
                    focused = true
                    Task { @MainActor in NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
                }
        } else {
            title
                .font(font)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusRow)
                    .fill(hovered ? IMuxColor.tabHover : Color.clear))
                .contentShape(Rectangle())
                .onHover { inside in
                    hovered = inside
                    // The cursor becomes the text-input I-beam: you see at a glance that it can be edited right here.
                    (inside ? NSCursor.iBeam : NSCursor.arrow).set()
                }
                // The system `.help` takes a moment to appear; this one appears as soon as you hover (after the "Rename" of the Claude desktop app).
                .overlay(alignment: .bottomLeading) {
                    if hovered {
                        Text(L10n.tr("Rename", comment: "Session title field"))
                            .font(IMuxMetric.ui(IMuxMetric.fontSmall, .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.black.opacity(0.85)))
                            .fixedSize()
                            .offset(x: 10, y: 24)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.08), value: hovered)
                .zIndex(10)
                .onTapGesture(perform: begin)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(L10n.tr("Rename", comment: "Session title field"))
        }
    }

    /// An unrenamed session (tmux's default pure-digit name) is written `tmux $ID`, the same rule as the sidebar (`SessionSidebar.titleText`).
    private var title: Text {
        guard SessionRowText.isDefaultName(name) else { return Text(name).foregroundStyle(IMuxColor.fg) }
        return Text(verbatim: "tmux ").foregroundStyle(IMuxColor.fg2)
            + Text(verbatim: sessionID).foregroundStyle(IMuxColor.fg)
    }

    private func begin() {
        draft = name
        editing = true
        if let window = NSApp.keyWindow {
            guardedWindow = window
            TerminalFocus.beginRenaming(window)
        }
    }

    private func commit() {
        let next = SessionRename.normalized(draft: draft, current: name)
        end(restoreTerminalFocus: true)
        if let next { onRename(next) }
    }

    private func end(restoreTerminalFocus: Bool) {
        editing = false
        guard let window = guardedWindow else { return }
        guardedWindow = nil
        TerminalFocus.endRenaming(window)
        if restoreTerminalFocus, let terminal = TerminalFocus.terminal(in: window) {
            TerminalFocus.claim(terminal)
        }
    }
}
