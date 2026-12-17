import Foundation

/// The main area's destination: the terminal (default), the port view, the Runbook view — exactly one at a time
/// (spec 2026-10-22-imux-runbook-main-view-design §2).
///
/// The port view's toggle is still on `PortForensicsModel` (polling follows it, see `PortPanelPresence`),
/// and the Runbook's toggle is here. Mutual exclusion is maintained only by these entry points: close the other before opening one.
/// The port view's own internal `openPanel(port:)` (expanding a row) does not go through here — the Runbook is already closed then.
extension IMuxSession {
    /// The terminal is replaced by another view (ports or the Runbook).
    public var isTerminalHidden: Bool { ports.isPanelOpen || isRunbookOpen }

    /// Back to the terminal: clicking a session / window row, creating a session, ⌘W, and switching over after running a command all go through here.
    public func showTerminal() {
        ports.closePanel()
        isRunbookOpen = false
    }

    public func openRunbook() {
        ports.closePanel()
        isRunbookOpen = true
    }

    /// The sidebar "Runbook" row, ⇧⌘R, the menu "Show Runbook".
    public func toggleRunbook() {
        if isRunbookOpen { isRunbookOpen = false } else { openRunbook() }
    }

    /// Open the port view; when `port` is non-nil expand that row (the conflict banner's "View").
    /// Open with a port (the port conflict banner's "View Ports", or the sidebar "Ports" row when there is a conflict): expand that row and fill the port number into the filter field.
    public func openPorts(port: Int?) {
        isRunbookOpen = false
        if let port { ports.pendingFilter = String(port) }
        ports.openPanel(port: port)
    }

    /// The sidebar "Ports" row, ⇧⌘P. When there is a conflict, opening expands the conflicting port.
    public func togglePorts() {
        if ports.isPanelOpen { ports.closePanel() } else { openPorts(port: ports.banner?.port) }
    }
}
