import Foundation

/// The screen the terminal area shows when the connection enters a "needs user intervention" state.
///
/// Pure logic (state -> copy + whether there is a way out), the same shape as `WindowCloseGuard`: the decision is
/// here and can be tested on its own, the view only lays it out. It is a type rather than scattered in `ContentView`'s
/// switch because the criterion "which states count as disconnected" has two consumers (whether the terminal area yields,
/// whether the floating hint retracts the letterbox bar); writing it once in each place would sooner or later drift.
///
/// The four situations have different fixes, so the copy and the commands differ too (which is exactly
/// why `ConnectionStatus` splits them into four cases):
/// - `.tmuxUnavailable`: install tmux / upgrade tmux;
/// - `.versionMismatch`: continue with a tmux that matches the server, or restart the server after confirmation;
/// - `.noSessions`: create a session inside the app (§53 Case 0, `IMuxSession.createFirstSession`);
/// - `.failed`: the connection dropped or never connected, just retry.
struct RecoveryPrompt: Equatable {
    let title: String
    let detail: String
    /// The command the user must type in a terminal (the page carries "Copy"); nil = this state is not solved by typing a command.
    let command: String?
    /// Extra notes after the command (side effects of an upgrade, etc.).
    var note: String? = nil
    /// A web page to open first (brew.sh when Homebrew is not installed).
    var link: URL? = nil
    /// The action when iMux can install / upgrade tmux for the user (`TmuxInstallAction`); nil = the user can only follow the command themselves.
    var installAction: TmuxInstallAction? = nil
    /// The two ways out on a version mismatch (continue with the matching tmux / restart the server), laid out by `TmuxVersionMismatchPanel`.
    var versionMismatch: TmuxVersionMismatch? = nil
    /// The retry button's label: "Check Again" when tmux is unavailable (click it after installing tmux, no need to restart iMux), otherwise "Reconnect".
    var retryTitle = L10n.tr("Reconnect", comment: "Recovery page button")
    /// Whether the terminal area shows a "New session" button.
    let offersNewSession: Bool
    /// Whether to show the retry button. Not shown when there are no sessions (owner decision, 2026-10-24): reconnecting still finds no sessions; sessions are created elsewhere
    /// (`tmux new` in a terminal), and returning to iMux re-detects automatically (`ContentView`'s didBecomeActive).
    var offersRetry = true

    /// - Returns: nil = the connection is fine, the terminal area shows the terminal as usual.
    init?(status: ConnectionStatus) {
        switch status {
        case .idle, .connecting, .connected:
            return nil
        case .tmuxUnavailable(let problem):
            title = L10n.tr("tmux is unavailable", comment: "Recovery page title")
            let advice = TmuxSetupAdvice(problem)
            detail = advice.detail
            command = advice.command
            note = advice.note
            link = advice.link
            installAction = TmuxInstallAction(problem)
            offersNewSession = false
            retryTitle = L10n.tr("Check Again", comment: "Recovery page button")
        case .versionMismatch(let mismatch):
            title = L10n.tr("tmux versions don't match", comment: "Recovery page title")
            let advice = TmuxVersionMismatchAdvice(mismatch)
            detail = advice.detail
            command = nil
            note = advice.note
            versionMismatch = mismatch
            offersNewSession = false
            retryTitle = L10n.tr("Check Again", comment: "Recovery page button")
        case .noSessions:
            title = L10n.tr("No sessions available", comment: "Recovery page title")
            detail = L10n.tr("tmux has no sessions right now; the server exits on its own when the last one closes.", comment: "Recovery page detail")
            command = nil
            offersNewSession = true
            offersRetry = false
        case .failed(let message):
            title = L10n.tr("Disconnected", comment: "Recovery page title")
            detail = message
            command = nil
            offersNewSession = false
        }
    }
}
