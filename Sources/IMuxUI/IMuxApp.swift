import AppKit
import SwiftUI

/// Bootstraps a real macOS app.
///
/// A SwiftPM executable target is top-level code and cannot use `@main struct App: SwiftUI.App`,
/// so NSApplication is built by hand. The `.regular` policy is the key: without it the process does not appear in the Dock,
/// cannot get keyboard focus, and **input methods do not work either**.
@MainActor
public func runIMuxApp<Root: View>(title: String, rootView: Root) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)

    // The base size is only "how big one block alone should be", see `WindowSizing.baseContentSize`.
    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: WindowSizing.baseContentSize),
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        backing: .buffered, defer: false)
    window.title = title
    applyChrome(to: window)

    // Level 1 of size priority: the one from the last close.
    //
    // The return value of `setFrameUsingName` is exactly "whether one was saved" — it only reads and does not write, so it can be taken first
    // as a signal, and only then set the autosave name to start recording. Setting the autosave name first would make AppKit
    // write the current frame into defaults immediately, after which "first launch" could never be told apart again.
    let restored = window.setFrameUsingName(WindowAutosizer.autosaveName)
    if !restored { window.center() }
    window.setFrameAutosaveName(WindowAutosizer.autosaveName)
    // Only if nothing was restored does level 2 apply (sized by block count), done by `WindowAutosizer` after the first snapshot arrives.
    WindowAutosizer.needsInitialSizing = !restored

    // **This must come after the section above.** Installing the hosting view immediately runs a layout pass, and SwiftUI's
    // `onAppear` follows right away — `WindowAutosizer` is constructed exactly there, and reads
    // `needsInitialSizing` at construction. If the view is installed first, it reads the default true, so the "has a saved size"
    // level never takes effect: measured as being recomputed by block count on every launch, with hand-tuned sizes not kept.
    window.contentView = NSHostingView(rootView: rootView)
    window.makeKeyAndOrderFront(nil)

    FolderOpenRequests.shared.confirm = FolderOpenRequests.confirmWithAlert
    let delegate = IMuxAppDelegate()
    delegate.window = window
    app.delegate = delegate
    IMuxAppDelegate.retained = delegate

    // Without this step a process launched from a terminal does not grab focus, and the first click is what takes effect.
    app.activate(ignoringOtherApps: true)

    installMinimalMainMenu(app: app, title: title)
    app.run()
    fatalError("NSApplication.run does not return")
}

/// Make the self-drawn 40pt title bar take over the strip of the system title bar.
///
/// **Tried hanging an empty `NSToolbar` + `.unifiedCompact` and backed out.** The idea was to have the system center the traffic lights
/// vertically in the 40pt, saving manual alignment; measured (launched the app, screenshot measured) it added another roughly 38pt band **above** our content,
/// making the total height about 85pt, while the design spec's title bar is 40pt in all.
///
/// Now it only does `fullSizeContentView` + a transparent title bar: content fills from y=0, the traffic lights float at the standard
/// position the system gives, 78pt of leading space is left to clear them, and the title row is vertically centered (not the design spec's `flex-end`) —
/// this minimizes the offset between the two center lines. Manually moving the frame of `standardWindowButton` is notorious for
/// breaking after system updates, and is not worth betting on for a few pt.
@MainActor
private func applyChrome(to window: NSWindow) {
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    // The system divider between the title bar and the content must be removed — we draw `--sep` ourselves at the bottom of the title bar.
    window.titlebarSeparatorStyle = .none
    window.backgroundColor = IMuxColor.nsDyn(dark: NSColor(srgbRed: 0.09, green: 0.09,
                                                           blue: 0.102, alpha: 1),
                                             light: NSColor(srgbRed: 0.902, green: 0.898,
                                                            blue: 0.922, alpha: 1))
}

/// Without a menu bar neither Cmd+Q nor Cmd+W works, and some input-method switching shortcuts also depend on
/// a main menu existing. Build a minimal one by hand.
@MainActor
private func installMinimalMainMenu(app: NSApplication, title: String) {
    let mainMenu = NSMenu()
    let appMenuItem = NSMenuItem()
    mainMenu.addItem(appMenuItem)

    let appMenu = NSMenu()
    appMenu.addItem(makeCheckForUpdatesMenuItem())
    appMenu.addItem(makeSettingsMenuItem())
    appMenu.addItem(NSMenuItem.separator())
    appMenu.addItem(withTitle: "Hide \(title)", action: #selector(NSApplication.hide(_:)),
                    keyEquivalent: "h")
    appMenu.addItem(NSMenuItem.separator())
    appMenu.addItem(withTitle: "Quit \(title)", action: #selector(NSApplication.terminate(_:)),
                    keyEquivalent: "q")
    appMenuItem.submenu = appMenu

    let editMenuItem = NSMenuItem()
    mainMenu.addItem(editMenuItem)
    let editMenu = NSMenu(title: "Edit")
    editMenu.addItem(withTitle: "Copy", action: Selector(("copy:")), keyEquivalent: "c")
    editMenu.addItem(withTitle: "Paste", action: Selector(("paste:")), keyEquivalent: "v")
    editMenu.addItem(withTitle: "Select All", action: Selector(("selectAll:")), keyEquivalent: "a")
    editMenuItem.submenu = editMenu
    mainMenu.addItem(makeCommandMenuItem())

    app.mainMenu = mainMenu
}

@MainActor
final class IMuxAppDelegate: NSObject, NSApplicationDelegate {
    /// NSApplication.delegate is weak, so we must hold it ourselves.
    /// Marked @MainActor rather than adding a lock: AppKit's delegate is only ever accessed on the main thread anyway.
    static var retained: IMuxAppDelegate?
    var window: NSWindow?

    nonisolated func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// `imux://open?path=…` sent by Finder's right-click "Open in iMux" (spec 2026-10-26-imux-finder-open-design).
    /// Confirm first and then queue (`FolderOpenRequests`: rate limit + confirmation dialog).
    func application(_ application: NSApplication, open urls: [URL]) {
        window?.makeKeyAndOrderFront(nil)
        FolderOpenRequests.shared.receive(urls)
    }

    /// Closing the window should not kill tmux — this is the product's core promise (design doc §34).
    ///
    /// The only thing to clean up is **the server-side state we changed**:
    /// `detach-on-destroy` (`DetachOnDestroy.restoreMarked`). It outlives the process, and if not changed back
    /// the server stays at `off`, the behavior of typing `exit` in iTerm changes along with it, and there is no clue
    /// as to who did it. (Window sizes pinned by old versions are not restored here; the next connection's
    /// `WindowPinning.healStalePins` covers them.)
    ///
    /// `assumeIsolated` is safe: AppKit posts this notification only on the main thread.
    nonisolated func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            DetachOnDestroy.terminationCleanup?()
            // Command book: stop scanning and write to disk synchronously; changes still in debounce must not be lost.
            CommandBookCoordinator.terminationHook?()
        }
    }
}
