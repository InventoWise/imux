import AppKit
import SwiftUI

/// An item of the ⋮ menu (title bar, path bar) and of the path context menu. One with neither an action nor a submenu is not a menu item but a separator.
struct BlockMenuItem {
    var title: String
    /// Used only to mark the shortcut on the right of the menu item; what actually recognizes the key is `PaneShortcut`.
    var key: String = ""
    var modifiers: NSEvent.ModifierFlags = []
    var enabled = true
    /// A dangerous action ("Kill Session…"): drawn as red text in the native menu, with a light red background on hover (`DestructiveMenuItemView`; owner decision, 2026-10-28).
    var destructive = false
    /// SF Symbol name; nil = no icon. Context menus (file rows, terminal area, path bar) give every item one (owner decision, 2026-10-26).
    var icon: String? = nil
    /// A ready-made image (a browser's app icon); when present, `icon` is not used. Only the native menu (`nsMenu`) draws it.
    var image: NSImage? = nil
    /// non-nil = this item expands into a submenu (the terminal area's context menu "Command History"); `action` is not used.
    var submenu: [BlockMenuItem]? = nil
    var action: (() -> Void)?

    static var separator: BlockMenuItem { BlockMenuItem(title: "") }

    var isSeparator: Bool { action == nil && submenu == nil }
}

extension BlockMenuItem {
    /// Pops up the native menu below the button. `frame` is the button's position in `.global` (shared by the in-block title bar button and others).
    @MainActor
    static func popUp(_ items: [BlockMenuItem], below frame: CGRect) {
        guard let window = NSApp.currentEvent?.window ?? NSApp.keyWindow,
              let content = window.contentView else { return }
        let menu = nsMenu(items)
        // `.global` has its origin at the top-left of the window content view; when the content view is not flipped, convert to a bottom-left origin.
        let y = content.isFlipped ? frame.maxY + 4 : content.bounds.height - frame.maxY - 4
        menu.popUp(positioning: nil, at: NSPoint(x: frame.minX, y: y), in: content)
    }

    /// Pops up the native menu **upward** from the button's top edge (the Settings entry at the very bottom of the left column: there is no room below).
    /// The point of `popUp(positioning:at:in:)` is the menu's top-left corner, so the menu height has to be measured first and then pushed up.
    @MainActor
    static func popUp(_ items: [BlockMenuItem], above frame: CGRect) {
        guard let window = NSApp.currentEvent?.window ?? NSApp.keyWindow,
              let content = window.contentView else { return }
        let menu = nsMenu(items)
        let height = menu.size.height
        let y = content.isFlipped ? frame.minY - 4 - height : content.bounds.height - frame.minY + 4 + height
        menu.popUp(positioning: nil, at: NSPoint(x: frame.minX, y: y), in: content)
    }
}

/// Draws the same group of menu items as SwiftUI menu content (for `.contextMenu`).
struct BlockMenuContent: View {
    let items: [BlockMenuItem]

    var body: some View {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
            if let submenu = item.submenu {
                Menu { BlockMenuContent(items: submenu) } label: { label(item) }.disabled(!item.enabled)
            } else if let action = item.action {
                Button(role: item.destructive ? .destructive : nil, action: action) { label(item) }.disabled(!item.enabled)
            } else {
                Divider()
            }
        }
    }
}

extension BlockMenuContent {
    @ViewBuilder
    private func label(_ item: BlockMenuItem) -> some View {
        if let icon = item.icon { Label(item.title, systemImage: icon) } else { Text(item.title) }
    }
}

/// The path bar's menu (shared by ⋮ and right-click).
enum PathMenu {
    /// When `adopt` is non-nil there is one extra item "Move to the Group of the Current Folder" (only the path bar offers it, file rows do not).
    static func items(path: String, base: String?, adopt: (() -> Void)? = nil) -> [BlockMenuItem] {
        var items = [
            BlockMenuItem(title: L10n.tr("Copy Relative Path", comment: "Path menu"),
                          icon: "point.topleft.down.to.point.bottomright.curvepath") { copy(relative(path, to: base)) },
            BlockMenuItem(title: L10n.tr("Copy Absolute Path", comment: "Path menu"), icon: "link") { copy(path) },
        ]
        if let adopt {
            items += [.separator, BlockMenuItem(title: L10n.tr("Move to the Group of the Current Folder", comment: "Path menu"),
                                                icon: "tray.and.arrow.down", action: adopt)]
        }
        return items
    }

    /// Relative to the session's start directory (`#{session_path}`, the same one the sidebar grouping uses). When not under it,
    /// walk up with `..`; with no start directory, fall back to the absolute path.
    static func relative(_ path: String, to base: String?) -> String {
        guard let base, !base.isEmpty else { return path }
        let target = URL(fileURLWithPath: path).standardized.pathComponents
        let origin = URL(fileURLWithPath: base).standardized.pathComponents
        var shared = 0
        while shared < min(target.count, origin.count), target[shared] == origin[shared] { shared += 1 }
        let parts = Array(repeating: "..", count: origin.count - shared) + target[shared...]
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
