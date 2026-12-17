import Foundation

/// Line-by-line field format of `lsof -F`: the first character of each line is the field name, the rest is the value.
/// `p`=pid (starts a new process group) · `R`=ppid · `c`=command name · `u`=uid ·
/// `L`=login name · `f`=fd (starts a new file group) · `n`=name (address).
///
/// Multiple fds of the same process merge into one `Listener` — a dual-stack listen yields two or more,
/// and treating them as two occupants would show two identical kill buttons in the panel.
public enum LsofOutput {
    public static func parse(_ text: String) -> [Listener] {
        var out: [Listener] = []
        var pid: Int32?
        var ppid: Int32 = 0
        var command = ""
        var user = ""
        var addresses: [String] = []

        func flush() {
            guard let p = pid else { return }
            out.append(Listener(pid: p, ppid: ppid, user: user,
                                commandName: command, addresses: addresses))
            pid = nil; ppid = 0; command = ""; user = ""; addresses = []
        }

        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let tag = raw.first else { continue }
            let value = String(raw.dropFirst())
            switch tag {
            case "p": flush(); pid = Int32(value)
            case "R": ppid = Int32(value) ?? 0
            case "c": command = value
            case "L": user = value
            // No de-duplication: a dual-stack listen (IPv4+IPv6) often reports two addresses whose text is **literally identical**
            // (e.g. both fds of rapportd are "*:49158") — they are
            // two real sockets, only lsof's simplified `n` field can't tell the protocol family apart from the text.
            // De-duplicating by value would squash such a dual-stack case into one address, contradicting the requirement "multiple fds merge into one Listener,
            // and the addresses should all be kept" (the real-machine fixture lsof-multi.txt is exactly this case).
            case "n": addresses.append(value)
            default: break
            }
        }
        flush()
        return out.filter { $0.pid > 0 }
    }

    /// Output of `lsof -a -p PID -d cwd -Fn`: `p<pid>` / `fcwd` / `n<path>`, take the first `n`.
    public static func cwd(_ text: String) -> String? {
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) where raw.first == "n" {
            let path = String(raw.dropFirst())
            return path.isEmpty ? nil : path
        }
        return nil
    }
}
