import CommandBook

/// The two things the Runbook button needs (title bar, `TitleBarView`; it used to be a row in the sidebar menu group).
/// A value type: `SessionSidebar` is public and does not hold the coordinator directly.
public struct RunbookRowState: Equatable, Sendable {
    let isOpen: Bool
    /// Number of running entries (counted both in tmux and in external terminals); when not open it is the badge at the button's top right.
    let runningCount: Int

    public init(isOpen: Bool, runningCount: Int) {
        self.isOpen = isOpen
        self.runningCount = runningCount
    }

    init(isOpen: Bool, document: CommandBookDocument) {
        // The same criterion as the status dot in the Runbook (`activeRuns`: stopping ones do not count), so the numbers line up.
        let running = Set(document.running.activeRuns.map(\.entryID))
        self.init(isOpen: isOpen,
                  runningCount: document.entries.filter { running.contains($0.id) && !document.isHidden($0.id) }.count)
    }
}
