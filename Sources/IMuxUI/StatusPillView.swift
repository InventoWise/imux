import SwiftUI

/// The floating hint at the lower right of the terminal area. **It replaces the bottom status bar** (design draft view 6): the sidebar and terminal area run from the window top
/// to the window bottom (same as the Claude desktop app), and the 23pt band across the full width has no place left.
///
/// Each thing the status bar used to hold has its own new home; only the three that have **nowhere else to go** stay here, and appear only when there is content:
/// - `notice`: a window operation failed, the command book's undo hint, etc. `AppModel` clears it itself after 5 seconds,
///   and this only displays, it does not time;
/// - "Size determined by other clients": permanently shown while the session is still connected by other tmux clients;
/// - Connecting. Disconnected / failed / no session is explained by the terminal area's recovery panel (`RecoveryPrompt`).
///
/// Removed: the connected session name (sidebar selected row), cwd (block header cwd bar), window / pane counts (sidebar sub-rows),
/// the port conflict chip (orange dot on the toolbar port button + terminal area banner).
///
/// Floats over the content and takes no layout: appearing and disappearing do not make the terminal height jump (which would trigger a tmux size sync).
struct StatusPillView: View {
    let status: ConnectionStatus
    let isLetterboxed: Bool
    let notice: String?

    private var items: [(text: String, help: String?)] {
        var items: [(String, String?)] = []
        if case .connecting = status { items.append(("◌ " + L10n.tr("Connecting…", comment: "Status pill"), nil)) }
        // In the disconnected state this sentence never appears, no extra guard needed: `teardownConnection` replaces the whole
        // retired controller with a clean placeholder, and the shared marker and grid go with it.
        if isLetterboxed {
            items.append((L10n.tr("Size set by another client", comment: "Status pill"),
                          L10n.tr("Another tmux client is attached to this session. The window size is shared, so iMux leaves it alone rather than shrink the other terminal.", comment: "Status pill tooltip")))
        }
        if let notice { items.append((notice, nil)) }
        return items
    }

    var body: some View {
        let items = items
        if !items.isEmpty {
            VStack(alignment: .trailing, spacing: 4) {
                ForEach(items.indices, id: \.self) { index in
                    Text(items[index].text)
                        .font(IMuxMetric.ui(IMuxMetric.fontSmall))
                        .foregroundStyle(IMuxColor.fg)
                        .lineLimit(2)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: IMuxMetric.radiusTab)
                            .fill(IMuxColor.panel))
                        .overlay(RoundedRectangle(cornerRadius: IMuxMetric.radiusTab)
                            .strokeBorder(IMuxColor.menuBorder, lineWidth: 1))
                        .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
                        .help(items[index].help ?? "")
                }
            }
            .frame(maxWidth: 420, alignment: .trailing)
            .padding(10)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }
}
