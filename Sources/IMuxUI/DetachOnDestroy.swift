import Foundation
import TmuxCore

/// Make `exit` closing the last pane **not take our control client down with it**.
///
/// tmux's `detach-on-destroy` defaults to `on`: when the session a client is attached to is
/// destroyed, the client exits with it. iMux keeps only **one** control connection and follows focus by `switch-client`
/// (design doc §23), so when the user types `exit` in **any** terminal,
/// as long as it is the last pane of the currently attached session, the whole connection drops.
///
/// Measured (tmux 3.6a, a controlled experiment on a dedicated socket):
///
/// ```text
/// default                 kill the attached session → client count 1 → 0, %exit received
/// detach-on-destroy off   same operation            → client count 1 → 1, no %exit
/// ```
///
/// The cost, stated clearly: this is a **server-side global session option**, and while iMux runs the user's own
/// tmux clients in a terminal are also affected (when a session is destroyed they switch to another session instead of exiting).
///
/// ## Why the original value is recorded on the server
///
/// The first version kept the original value only in process memory and restored it on exit — but **the exit path was never wired up**
/// (`IMuxSession.shutdown()` has no caller in production code; the tests call it themselves so they stayed green),
/// and when the process does not exit normally (crash, force kill, memory reclaimed by the system) it is bound to be lost. The consequence of losing it is that
/// the server stays at `off`, and the next launch reads `off` and takes it as the user's own setting, so no one ever changes it back.
///
/// So it follows the same approach as pinning sizes for old versions (`WindowPinning`): **before changing**, write the original value into a user option
/// as a marker, and restoration goes by the marker:
/// - On exit: `DetachOnDestroy.terminationCleanup` → `restoreMarked` (a synchronous subprocess);
/// - The previous process vanished before it could restore: the marker is still there and is recognized all the same at this exit.
///
/// ## Why it is not changed back on disconnect
///
/// The disconnect flow (command timeout, `%exit`, reconnect, `shutdown()`) **must not wait for a server reply**. The first version
/// changed it back through the control client in `IMuxSession.teardownConnection`, and `TmuxControlClient.run`
/// waits forever when no reply comes: when the server is frozen (SIGSTOP) that `await` never returns, the disconnect flow
/// hangs, the state never reaches "Disconnected", and the reconnect entry never appears —
/// `ReconnectTests.frozenServerIsDetectedByCommandTimeout` actually hung for 10 minutes.
/// There is also no connection to protect at disconnect, and changing it back buys nothing; the original value stays in the marker, awaiting the exit cleanup.
///
/// The order is arranged for "the process vanishes halfway": **write the marker first, then change the value; changing the value back and clearing the marker go in the same
/// command string**. Whichever step it vanishes after, what is left on the server is a state that can still be restored correctly next time.
enum DetachOnDestroy {
    /// The tmux user option used as the marker, whose value is the original value. Named in the same style as `WindowPinning.marker`.
    static let marker = "@imux_detach_on_destroy"

    /// After connecting: record the original value in the marker, then change it to `off`.
    ///
    /// **Change it only when the original value was read successfully**; if it cannot be read, do nothing — better not to fix than to leave the user's
    /// server in a state we cannot restore.
    ///
    /// When the current value is already `off`, touch nothing and write no marker: either it is the user's own setting, or the previous
    /// process changed it and its marker is still there — restoring goes by that marker all the same, and there is no need to know which here.
    @MainActor
    static func suppress(using client: TmuxControlClient) async {
        guard let current = await read("show-options -gv detach-on-destroy", using: client),
              current != "off" else { return }
        guard let marked = try? await client.run("set-option -g \(marker) \(current)"),
              !marked.isError else { return }
        _ = try? await client.run("set-option -g detach-on-destroy off")
    }

    /// On exit, change it back by the marker: `applicationWillTerminate` is synchronous and cannot `await` anything,
    /// so it goes through a synchronous subprocess (`runTmux`).
    ///
    /// Changing the value and clearing the marker go in **one command string**: when an earlier command in the string fails tmux does not go on to execute the later one
    /// (measured, evidence from a deleted old unpin string: `can't find window: @99`, exit code 1, the whole string aborted at that one), so if the change cannot be reverted the
    /// marker is not cleared first.
    static func restoreMarked(tmuxPath: String, socketName: String) {
        let original = runTmux(
            tmuxPath: tmuxPath,
            arguments: ["-L", socketName, "show-options", "-gqv", marker])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else { return }
        _ = runTmux(
            tmuxPath: tmuxPath,
            arguments: ["-L", socketName, "set-option", "-g", "detach-on-destroy", original,
                        ";", "set-option", "-gu", marker])
    }

    /// Synchronous cleanup to run before exit.
    ///
    /// AppKit's `applicationWillTerminate` is **synchronous**, while what needs cleaning lives in
    /// `IMuxSession` — held by SwiftUI's `@State`, which the `runIMuxApp` layer
    /// cannot reach at all. This static hook is the only joint between the two.
    ///
    /// Why it is worth a separate path just for exit: Cmd+Q is **the most commonly taken** path, not a corner case.
    /// If it is ignored, every normal exit would leave the server at `detach-on-destroy off`,
    /// until the next iMux launch gets a chance to recognize the marker.
    @MainActor static var terminationCleanup: (() -> Void)?

    /// The only synchronous subprocess entry point of the exit cleanup.
    ///
    /// Time-bounded: when the server is frozen a tmux command never returns, and the old way left Cmd+Q unable to ever quit.
    /// A timeout and a failure to launch both return an empty string, and a caller that reads an empty string backs off — what is missed is covered by the marker (the marker is on the
    /// server and valid across processes).
    static func runTmux(tmuxPath: String, arguments: [String]) -> String {
        (try? BoundedSubprocess.capture(tmuxPath, arguments, timeout: quitCleanupTimeout))
            .flatMap { $0 } ?? ""
    }

    /// The upper bound for each tmux command on the exit path. A local command round trip is in milliseconds, so 1 second is already three orders of magnitude.
    static let quitCleanupTimeout: Duration = .seconds(1)

    /// Read an option's value: an error, no such option, or an empty string are all treated as unreadable.
    @MainActor
    private static func read(_ command: String, using client: TmuxControlClient) async -> String? {
        guard let response = try? await client.run(command), !response.isError,
              let value = response.lines.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
}
