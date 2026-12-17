/// Which session to attach at launch / reconnect: the one tmux remembers as "most recently attached".
///
/// A control client's `switch-client` updates the target's `session_last_attached`, and it is kept after disconnecting
/// (measured 2026-10-15 on an isolated socket, tmux 3.6a). iMux switches to whichever session it is looking at,
/// so this is "the one viewed last time" — iMux does not need to store it itself (spec 2026-10-15 §6.3).
enum BootstrapSession {
    /// Timestamp first and the user field (the name) in the last cell (repo convention); split once on the first space.
    static let format = "#{session_last_attached} #{session_name}"

    /// A session that was never attached has an empty-string timestamp and sorts after all that were; on a tie, the first to appear wins.
    static func pick(from output: String) -> String? {
        var best: (stamp: Int, name: String)?
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[1].isEmpty else { continue }
            let stamp = Int(parts[0]) ?? -1
            if best.map({ stamp > $0.stamp }) ?? true {
                best = (stamp, String(parts[1]))
            }
        }
        return best?.name
    }
}
