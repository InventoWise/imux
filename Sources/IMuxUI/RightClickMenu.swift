import AppKit
import SwiftUI

extension BlockMenuItem {
    /// The same set of menu items made into a native `NSMenu` (shared by the ⋮ button and right-click).
    @MainActor
    static func nsMenu(_ items: [BlockMenuItem]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            if item.isSeparator { menu.addItem(.separator()); continue }
            let entry = NSMenuItem(title: item.title, action: nil, keyEquivalent: item.key)
            entry.keyEquivalentModifierMask = item.modifiers
            entry.isEnabled = item.enabled
            if let image = item.image {
                entry.image = image
            } else if let icon = item.icon {
                entry.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            }
            if let submenu = item.submenu {
                entry.submenu = nsMenu(submenu)
            } else if let action = item.action {
                let target = MenuActionTarget(action)
                entry.action = #selector(MenuActionTarget.run)
                entry.target = target
                entry.representedObject = target  // NSMenuItem.target is a weak reference; this holds it
                // Dangerous items are drawn entirely by hand (red text, light-red hover background); the action is still attached, and keyboard ↩ goes through it.
                if item.destructive { entry.view = DestructiveMenuItemView(title: item.title, icon: item.icon) }
            }
            menu.addItem(entry)
        }
        return menu
    }
}

final class MenuActionTarget: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func run() { action() }
}

/// Context menu that calls back before popping up (file rows use it for "right-click selects", same as Finder).
///
/// Not SwiftUI `.contextMenu`: it gives the view no callback when popping the menu, so the row cannot be selected within the same right-click.
/// Overlays an NSView that claims clicks only on right-click (or Control-click); for other events `hitTest` returns nil and they pass through unchanged,
/// so single click, double click and hover are still handled by SwiftUI as before.
struct RightClickMenu: NSViewRepresentable {
    let onOpen: () -> Void
    let items: () -> [BlockMenuItem]

    func makeNSView(context: Context) -> Catcher { Catcher() }

    func updateNSView(_ view: Catcher, context: Context) {
        view.onOpen = onOpen
        view.items = items
    }

    final class Catcher: NSView {
        var onOpen: () -> Void = {}
        var items: () -> [BlockMenuItem] = { [] }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            let secondary = event.type == .rightMouseDown || event.type == .rightMouseUp
                || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            return secondary ? super.hitTest(point) : nil
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            onOpen()
            return BlockMenuItem.nsMenu(items())
        }
    }
}
