import Foundation

public struct ProcessFacts: Equatable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let user: String
    /// Full command line. `ps` is readable for **all users**, so we can still provide it for other people's processes,
    /// just without a kill button (see `PortForensicsModel.canTerminate`).
    public let command: String

    public init(pid: Int32, ppid: Int32, user: String, command: String) {
        self.pid = pid; self.ppid = ppid; self.user = user; self.command = command
    }
}

public struct Listener: Equatable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let user: String
    public let commandName: String
    /// Multiple fds of the same process merge here. Dual-stack (IPv4+IPv6) is the norm, not an edge case.
    public let addresses: [String]

    public init(pid: Int32, ppid: Int32, user: String, commandName: String, addresses: [String]) {
        self.pid = pid; self.ppid = ppid; self.user = user
        self.commandName = commandName; self.addresses = addresses
    }
}

public struct DockerContainer: Equatable, Sendable {
    public let id: String
    public let name: String
    public let image: String
    public let ports: String

    public init(id: String, name: String, image: String, ports: String) {
        self.id = id; self.name = name; self.image = image; self.ports = ports
    }
}

/// Outcome of one port probe. Each of the four branches maps to one clear user-readable conclusion.
public enum ProbeOutcome: Equatable, Sendable {
    case listeners([Listener])
    /// Nobody listening. It held the port when the error was reported and had released it by the time you looked — real and common, must be expressible.
    case free
    /// netstat sees it, lsof doesn't = belongs to another user.
    case invisible(pids: [Int32])
    /// The probe itself is unusable (netstat format not recognized, command timed out).
    case probeUnavailable(reason: String)
}

public enum DockerLookup: Equatable, Sendable {
    case notDocker
    case container(DockerContainer)
    case dockerButUnreachable(reason: String)
}

/// Re-check before killing. **pids get reused**: between you seeing the panel and pressing the button,
/// that pid may already belong to another process, and the output of this feature is exactly what gets killed.
public enum KillGuard {
    /// The start time is the **strongest** signal, able to tell "is the same pid the same process" —
    /// `lstart` only has 1-second granularity and isn't deterministic in the mathematical sense, but the pid space has to wrap all the way around
    /// before reuse, so colliding with the same pid + same user + same command name within 1 second is impossible; so when both sides
    /// are available it has the final say. Command-name substring matching can't stop this feature's core scenario: restart a dev
    /// server → pid reuse → same user, command line still contains `node` → let through → what gets killed is the one that just started.
    ///
    /// Strings are **compared as is**, not parsed into `Date`: the same machine, same locale, same `ps`, character-for-character
    /// equal means the same process; parsing would only introduce a failure point nobody needs.
    ///
    /// The two `startedAt` branches are **asymmetric, and the criterion only looks at the `capturedStartedAt` side**:
    ///
    /// - `capturedStartedAt == nil` (the `look()` back then didn't capture it) → **don't look at
    ///   `currentStartedAt`**, fall straight back to pid/user/command-name substring matching. This is exactly the weak criterion this method
    ///   described at its start as "can't stop restart dev server + pid reuse" — that is to say,
    ///   if the `lstart` probe hiccups when the panel renders (`startedAt(pid:)` timing out also returns `nil`),
    ///   the whole pid-reuse defense degrades to command-name matching. **Keeping this fallback is a deliberate ruling**:
    ///   on this side we never had that signal, and refusing outright would make the whole feature unusable after one probe hiccup;
    ///   but the degradation **must be told to the user** and can't happen silently — the caller, per
    ///   `PortForensicsModel.Entry.identityCheckIsDegraded`, at the inline confirm step
    ///   explicitly tells the user "this time only the command name was compared".
    /// - `capturedStartedAt != nil` while `currentStartedAt == nil` (captured before,
    ///   can't be captured this time) → **fail-closed, refuse outright**. Here `nil` means "I don't know",
    ///   not "guess as you like"; like `current == nil` (`processTree()` didn't succeed),
    ///   at the place that decides whether to send SIGTERM, "don't know" can only mean refuse.
    public static func stillMatches(_ listener: Listener,
                                    current: ProcessFacts?,
                                    capturedStartedAt: String?,
                                    currentStartedAt: String?) -> Bool {
        guard let current else { return false }
        guard current.pid == listener.pid, current.user == listener.user,
              current.command.contains(listener.commandName) else { return false }
        // Captured before and not now = the probe is broken or the process is no longer the original one.
        // Fail closed like a processTree timeout — "I don't know" must not be translated into "OK to kill".
        if let capturedStartedAt {
            guard let currentStartedAt else { return false }
            return capturedStartedAt == currentStartedAt
        }
        // The start time was never captured — the three checks above (pid/user/command-name substring) are the whole criterion.
        // **This is a degradation, not an equivalent criterion**; the caller must let the user see it, see the doc comment.
        return true
    }
}
