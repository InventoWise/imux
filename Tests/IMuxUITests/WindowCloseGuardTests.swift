import Testing
@testable import IMuxUI

/// Confirmation decision for closing a tab (spec §30 / §34): kill-window kills the processes in the pane,
/// and an accidental kill is the least acceptable kind of failure, but a dialog must not pop up for every idle shell either.
/// The rule is testable and the dialog is not, so the decision lives in this pure function and `ContentView` only presents it.
@Suite("Confirmation decision for closing a tab")
struct WindowCloseGuardTests {
    @Test("An idle shell is closed directly", arguments: [
        "zsh", "bash", "fish", "sh",
        // Measured (real tmux 3.6a): the login shell's process comm is `-zsh`, but
        // `#{pane_current_command}` reports `zsh` with the leading `-` already stripped:
        // tmux itself does that step. A `-`-prefixed input is still covered here, as a defensive check.
        "-zsh",
        // Weak point 5 (boundary shapes of the shell-recognition list). Measured (real tmux 3.6a):
        // `pane_current_command` never returns a command name with a path: whether the pane runs
        // `/bin/zsh` or `zsh`, tmux reports the basename. These two groups test the defensive code
        // itself (in case some platform/version later behaves differently), not a path that is really taken.
        "/bin/zsh", "/usr/local/bin/fish",
    ])
    func idleShellClosesImmediately(command: String) {
        #expect(WindowCloseGuard.decision(activeCommand: command, isLastWindow: false)
                == .closeImmediately)
    }

    @Test("A non-shell foreground needs confirmation", arguments: [
        "claude", "vim", "npm", "docker",
        // The foreground command of a nested tmux is tmux itself, which must be confirmed rather than misjudged as idle. Measured (isolated
        // socket): after `env -u TMUX tmux attach`, the outer pane's pane_current_command
        // becomes "tmux": it is not in the shells list, so it takes the confirmation branch. This is a deliberately conservative choice:
        // kill-window sends SIGHUP to this nested client, which usually just means detach semantically (the inner
        // session survives), but "usually" is not "always", and the red line of §34 demands asking once too often rather than
        // killing directly by default in the gray area.
        "tmux",
    ])
    func runningProcessNeedsConfirmation(command: String) {
        let decision = WindowCloseGuard.decision(activeCommand: command, isLastWindow: false)
        guard case .confirm(let message) = decision else {
            Issue.record("confirmation should be required, got \(decision)"); return
        }
        #expect(message.contains(command), "the confirmation text should name the process: \(message)")
    }

    /// Killing the last window equals killing the session (same level as §34), so always confirm.
    @Test("The last window of a session is confirmed even if it is an idle shell")
    func lastWindowAlwaysConfirms() {
        let decision = WindowCloseGuard.decision(activeCommand: "zsh", isLastWindow: true)
        guard case .confirm(let message) = decision else {
            Issue.record("the last window must be confirmed"); return
        }
        #expect(message.contains("session"), "the text must make clear that the whole session will end: \(message)")
    }

    // MARK: - State drift during the modal: reconfirm

    // The three routes upgrade / unchanged / downgrade are covered by `FlowTests` through `WindowCloseFlow.afterApproval`
    // (which calls `reconfirm` internally); only the defensive branch of `reconfirm` itself is kept here.

    /// Defensive check: `.closeImmediately` never shows a dialog, so in theory it never actually reaches
    /// `reconfirm`, but the function must still behave deterministically on this input: let it through directly, no crash,
    /// no misjudgment.
    @Test("When approved is itself closeImmediately, let it through directly")
    func reconfirmNoOpForCloseImmediately() {
        let updated = WindowCloseGuard.reconfirm(approved: .closeImmediately) {
            .confirm(message: "never reached")
        }
        #expect(updated == nil)
    }

    // MARK: - The whole decision chain (previously zero coverage)

    /// The above all test single pure functions. What really bears load is **the chain that strings them together**:
    /// get the decision -> whether to show a dialog -> after the user agrees, re-check -> let it through or ask again. This chain used to
    /// exist only in two private methods of `ContentView` with no test at all: deleting the re-check lines
    /// (= putting back "kill a whole session with a stale approval") would turn no test red.
    /// Now the chain itself lives in `WindowCloseFlow` while the dialog stays in the UI, so the chain is testable.
    @Suite("Close decision chain")
    struct FlowTests {
        enum BeginCase: Sendable, CaseIterable {
            /// Abort when no decision can be computed (the session no longer exists)
            case nothingToClose
            /// An idle shell shows no dialog and is closed directly
            case idleShell
            /// When confirmation is needed, hand the text to the UI to show
            case needsConfirmation

            var decision: CloseDecision? {
                switch self {
                case .nothingToClose: nil
                case .idleShell: .closeImmediately
                case .needsConfirmation: .confirm(message: "vim is still running")
                }
            }
            var expected: CloseStep {
                switch self {
                case .nothingToClose: .abort
                case .idleShell: .close
                case .needsConfirmation: .ask(message: "vim is still running")
                }
            }
        }

        @Test("Step one: abort / close directly / hand to the UI for a dialog, per the decision", arguments: BeginCase.allCases)
        func beginMapsDecisionToStep(_ c: BeginCase) {
            #expect(WindowCloseFlow.begin(c.decision) == c.expected)
        }

        /// This is the only truly load-bearing one in the group: if during the modal "not the last one" flips to "is the last
        /// one", the stale approval must never silently close the whole session; it must ask again
        /// with the new text.
        @Test("When it is upgraded to \"last tab\" during the modal, ask again rather than closing directly")
        func escalationDuringTheModalAsksAgain() {
            let approved = WindowCloseGuard.decision(activeCommand: "vim", isLastWindow: false)
            let next = WindowCloseFlow.afterApproval(approved: approved) {
                WindowCloseGuard.decision(activeCommand: "vim", isLastWindow: true)
            }
            guard case .ask(let message) = next else {
                Issue.record("after the state is upgraded it must be reconfirmed, got \(next)"); return
            }
            #expect(message.contains("session"), "the reconfirmation text must make clear the session will be gone: \(message)")
        }

        @Test("Let it through when the re-check result is unchanged")
        func unchangedDecisionProceeds() {
            let approved = WindowCloseGuard.decision(activeCommand: "vim", isLastWindow: false)
            let next = WindowCloseFlow.afterApproval(approved: approved) {
                WindowCloseGuard.decision(activeCommand: "vim", isLastWindow: false)
            }
            #expect(next == .close)
        }

        @Test("Let it through when the re-check result became safer, without asking once more")
        func deescalationProceeds() {
            let approved = WindowCloseGuard.decision(activeCommand: "vim", isLastWindow: false)
            let next = WindowCloseFlow.afterApproval(approved: approved) {
                WindowCloseGuard.decision(activeCommand: "zsh", isLastWindow: false)
            }
            #expect(next == .close)
        }

        /// When even the session is gone at re-check time (`closeDecision` returns nil): fall back to the one the user
        /// already approved and close directly, do not abort. `kill-window` on a window that has already disappeared is a harmless no-op,
        /// while aborting would leave the user with "clicked close and nothing happened".
        @Test("The session has disappeared at re-check time: fall back to the approved decision and close directly")
        func vanishedSessionFallsBackToTheApprovedDecision() {
            let approved = WindowCloseGuard.decision(activeCommand: "vim", isLastWindow: false)
            #expect(WindowCloseFlow.afterApproval(approved: approved) { nil } == .close)
        }
    }
}
