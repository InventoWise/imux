import Foundation

/// **Ending a window** = `kill-window` = killing the processes inside. The decision about whether to confirm is centralized here,
///
/// ⚠️ Wording: what is meant here is always **window**, not tab. If the prompt says window and the user reads tab,
/// while the button does something else, people would think they clicked a harmless close.
/// The UI only presents -- the rules are testable, the dialog is not.
/// Which thing Cmd+W / the × of the block title bar / ⋮ "Close Split" closes.
///
/// **Only closes panes that came from a split, never the last one** (owner decision, 2026-10-16, after the Claude desktop app's
/// "Close split view"): with only one pane left the × is hidden, the menu item does not appear, and ⌘W does nothing. With a single pane,
/// ⌘W used to go to `kill-window`, and after the last window closed the main area would leave a blank panel with no terminal;
/// to close this last one, close the session from the left column.
///
/// Extracted as a pure function because it is **routing** and not UI: the criterion has only three inputs, all visible here,
/// while its host `ContentView.requestCloseFocused` is a SwiftUI private method,
/// and not a single line of it can be tested from outside.
public enum CloseTarget: Equatable, Sendable {
    case pane(String)

    /// - Parameters:
    ///   - paneCount: how many panes in the current window.
    ///   - focusedPaneID: the GUI-focused pane. When nil we do not know which to close and do nothing --
    ///     it must not fall back to closing the whole window, which is exactly the "closing the last one" to be ruled out.
    ///   - windowID: the current window. nil = nothing selected, nothing to do.
    public static func forCloseFocused(paneCount: Int,
                                       focusedPaneID: String?,
                                       windowID: String?) -> CloseTarget? {
        guard windowID != nil, paneCount > 1, let focusedPaneID else { return nil }
        return .pane(focusedPaneID)
    }
}

public enum CloseDecision: Equatable {
    case closeImmediately
    case confirm(message: String)
}

public enum WindowCloseGuard {
    /// Foreground commands judged "idle". A login shell carries a leading `-` (such as `-zsh`).
    ///
    /// Measured (real tmux 3.6a, isolated socket) two more points, neither needing a change to this list:
    /// 1. `#{pane_current_command}` never carries a path -- whether the same process is started as `zsh` or
    ///    `/bin/zsh`, tmux reports the basename, and `lastPathComponent` is
    ///    a defense for non-tmux callers (and future version changes), not a real required path.
    /// 2. A login shell's process comm is `-zsh`, but the `pane_current_command` tmux reports
    ///    is already `zsh` with the leading `-` removed -- tmux itself does that step. Here a possible leading `-` is still stripped,
    ///    likewise defensive, not a required path.
    private static let shells: Set<String> = ["sh", "bash", "zsh", "fish"]

    public static func decision(activeCommand: String, isLastWindow: Bool) -> CloseDecision {
        if isLastWindow {
            return .confirm(message: L10n.tr("This is the last window in this session. Ending it also ends the session.", comment: "Close window confirmation"))
        }
        let name = activeCommand.hasPrefix("-")
            ? String(activeCommand.dropFirst()) : activeCommand
        if shells.contains((name as NSString).lastPathComponent) {
            return .closeImmediately
        }
        return .confirm(message: L10n.tr("“\(activeCommand)” is still running. Closing will end it.", comment: "Close window confirmation"))
    }

    /// The user has already clicked "Close" on the dialog, agreeing to the `approved` text -- but
    /// during `NSAlert.runModal()` there is a nested run loop and the state may have changed
    /// (most typically: another client attached to the same session kills
    /// another window in those seconds, flipping "is it the last window"). Before really closing,
    /// ask again with `reevaluate`: only when the result is identical to `approved` do we let it through;
    /// once inconsistent, the old consent cannot cover the new consequence -- the caller must go through confirmation again with the new text,
    /// rather than silently doing the more serious thing with an expired consent.
    /// - Parameters:
    ///   - approved: the decision the user has seen and agreed to (the one computed before the dialog closed).
    ///   - reevaluate: recompute the decision by the latest state right now, usually just another call of
    ///     `decision(activeCommand:isLastWindow:)`. A closure rather than a passed value,
    ///     so the caller can take the latest reading on demand (for example after `Task.yield()`),
    ///     rather than a value already fixed at the moment the dialog closed.
    /// - Returns: `nil` means the close can be executed directly; non-`nil` is the freshly computed latest
    ///   decision, with which the caller should go through confirmation again, and must not decide for the user.
    public static func reconfirm(
        approved: CloseDecision, reevaluate: () -> CloseDecision
    ) -> CloseDecision? {
        // closeImmediately never pops a dialog and never really reaches this path -- kept defensively,
        // and `reevaluate` is not called (there is no "text the user consented to" to compare, and no need to ask again).
        guard case .confirm(let approvedMessage) = approved else { return nil }
        guard case .confirm(let currentMessage) = reevaluate(),
              currentMessage != approvedMessage
        else { return nil }
        return .confirm(message: currentMessage)
    }
}

/// The next step the UI should take when ending a window.
///
/// The dialog itself cannot be automated, but the chain "get the decision -> whether to pop up -> re-check after the user clicks confirm -> whether to let it through"
/// is pure, and extracted it can be tested. Before, it was scattered in `ContentView.requestClose` /
/// `handleClose`, so the whole chain had **not a single test**: deleting the re-check lines -- that is,
/// putting back "kill the whole session with an expired consent" -- would turn no test red.
public enum CloseStep: Equatable {
    /// Nothing to close (most likely the session was killed entirely from outside while the dialog was open).
    case abort
    /// Execute `kill-window` directly.
    case close
    /// Pop a confirmation box, with text message. After the user clicks "Close", go through `WindowCloseFlow.afterApproval`.
    case ask(message: String)
}

public enum WindowCloseFlow {
    /// First step: get the decision as of now and decide whether to pop up.
    /// - Parameter decision: `nil` means no decision can be computed (the session is gone).
    public static func begin(_ decision: CloseDecision?) -> CloseStep {
        switch decision {
        case nil: return .abort
        case .closeImmediately: return .close
        case .confirm(let message): return .ask(message: message)
        }
    }

    /// After the user clicked "Close" on the dialog: re-check by the latest state and then decide.
    ///
    /// During `NSAlert.runModal()` there is a nested run loop and the state may have changed within those seconds
    /// (most typically: another client kills another window, flipping "is it the last window").
    /// Let it through only when the text is identical; when inconsistent hand the new decision back to ask again -- the old consent cannot cover
    /// the new consequence.
    /// - Parameters:
    ///   - approved: the decision the user saw and agreed to.
    ///   - reevaluate: compute again. Returning `nil` means even the session is gone; in this case neither
    ///     escalate nor abort, fall back to the one the user already agreed to and close directly -- `kill-window` on
    ///     an already vanished window is a harmless no-op, while aborting would leave the user with "I pressed Close
    ///     and nothing happened".
    public static func afterApproval(
        approved: CloseDecision, reevaluate: () -> CloseDecision?
    ) -> CloseStep {
        let refreshed = reevaluate() ?? approved
        guard let updated = WindowCloseGuard.reconfirm(
            approved: approved, reevaluate: { refreshed })
        else { return .close }
        return begin(updated)
    }
}
