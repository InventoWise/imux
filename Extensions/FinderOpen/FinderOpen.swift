import AppKit
import FinderSync

/// The first-level Finder context-menu items "Open in iMux" (spec 2026-10-26-imux-finder-open-design) and "Copy Path" (owner decision, 2026-11-09).
///
/// The extension is sandboxed and cannot run tmux: it only encodes the selected directory as `imux://open?path=…`
/// (`FolderOpenURL`, the same source file as the main app) and hands it to the system; the main app creates a session on receipt. Not a SwiftPM target; `scripts/make-app.sh` compiles it with swiftc.
final class FinderOpen: FIFinderSync {
    override init() {
        super.init()
        // The menu shows for every directory: "open a terminal here" should not work only for some directories.
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems || menuKind == .contextualMenuForContainer else { return nil }
        let menu = NSMenu(title: "")
        let item = NSMenuItem(title: NSLocalizedString("Open in iMux", comment: "Finder context menu"),
                              action: #selector(open(_:)), keyEquivalent: "")
        item.image = Self.icon
        menu.addItem(item)
        let copy = NSMenuItem(title: NSLocalizedString("Copy Path", comment: "Finder context menu"),
                              action: #selector(copyPath(_:)), keyEquivalent: "")
        copy.image = Self.icon
        menu.addItem(copy)
        return menu
    }

    /// The menu item icon = the iMux app icon (`make-app.sh` copies it into the extension's Resources), drawn at 16pt in the menu.
    /// Falls back to an SF Symbol when it cannot be read.
    private static let icon: NSImage? = {
        guard let image = Bundle.main.image(forResource: "AppIcon") else {
            return NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
        }
        image.size = NSSize(width: 16, height: 16)
        return image
    }()

    /// Right-click on selected items: those items; right-click on the window background: this window's directory.
    private static func targetItems() -> [URL] {
        let controller = FIFinderSyncController.default()
        let selected = controller.selectedItemURLs() ?? []
        return selected.isEmpty ? [controller.targetedURL()].compactMap { $0 } : selected
    }

    @objc private func open(_ sender: AnyObject?) {
        let items = Self.targetItems()
        // Even with a multi-selection only one URL is sent: the main app shows a confirmation dialog for every URL.
        let url = FolderOpenURL.url(for: items) { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        }
        if let url { NSWorkspace.shared.open(url) }
    }

    /// Both files and directories can be copied; with a multi-selection one per line, like Finder's own "Copy as Pathname" (⌥).
    /// A sandboxed extension may write the general pasteboard, so there is no need to hand this to the main app.
    @objc private func copyPath(_ sender: AnyObject?) {
        let paths = Self.targetItems().map(\.path)
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }
}
