import AppKit
import SwiftTerm
import TmuxCore

/// Bypasses byte-by-byte forwarding on a few keys.
///
/// Background (measured on SwiftTerm 1.17.0): the bytes that Shift+Enter and Enter emit from `delegate.send`
/// are **exactly the same** (both `0d`), and enabling modifyOtherKeys changes nothing.
/// Yet Claude Code relies on telling them apart -- Shift+Enter inserts a newline, Enter submits.
///
/// Why an event monitor rather than a subclass overriding `keyDown`: although `TerminalView` is `open`,
/// `keyDown` is declared only as `public override`, which cannot be overridden across modules. The monitor is limited to
/// taking effect only when our view is the first responder, so its scope is equivalent to a subclass.
@MainActor
public final class SpecialKeyInterceptor {
    /// Returns true when handled; the key is no longer given to SwiftTerm's default encoding.
    public var onSpecialKey: ((TerminalKey) -> Bool)?

    private var monitor: Any?
    private weak var view: NSView?

    public init() {}

    public func install(on view: NSView) {
        uninstall()
        self.view = view
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let view = self.view,
                  view.window?.firstResponder === view else { return event }
            guard let key = Self.specialKey(for: event),
                  self.onSpecialKey?(key) == true else { return event }
            return nil          // swallow it, do not pass it down
        }
    }

    public func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        view = nil
    }

    // No deinit: a nonisolated deinit cannot touch @MainActor stored properties.
    // The owner (IMuxTerminalView's dismantleNSView) calls uninstall() explicitly.

    /// Keys that need to bypass byte-by-byte forwarding. **Keep this table as short as possible** --
    /// every added entry gives up the advantage that "the terminal itself knows how to encode".
    public static func specialKey(for event: NSEvent) -> TerminalKey? {
        let returnKeyCode: UInt16 = 36
        if event.keyCode == returnKeyCode, event.modifierFlags.contains(.shift) {
            return .shiftEnter
        }
        return nil
    }
}
