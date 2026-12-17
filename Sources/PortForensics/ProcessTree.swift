import Foundation

/// Parsing of `ps -axo pid=,ppid=,user=,command=` and walking back up the parent chain.
///
/// `command` **must come last**: it contains spaces. The first three columns contain no spaces (user is a login name),
/// so split on the first three whitespace runs and the rest is the command line.
public enum ProcessTree {
    public static func parse(_ text: String) -> [Int32: ProcessFacts] {
        var out: [Int32: ProcessFacts] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 3,
                                   omittingEmptySubsequences: true)
            guard parts.count == 4,
                  let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else { continue }
            // The `user` column is fixed-width left-aligned, often separated from `command` by several padding spaces;
            // after `split(maxSplits:)` has used up 3 splits, it returns the remainder as the last piece as is —
            // those padding spaces aren't eaten and stick to the front of command untouched. Trim them,
            // otherwise command carries a stretch of whitespace unrelated to the command itself.
            let command = String(parts[3]).trimmingCharacters(in: .whitespaces)
            out[pid] = ProcessFacts(pid: pid, ppid: ppid, user: String(parts[2]),
                                    command: command)
        }
        return out
    }

    /// Walk from itself to the root. `maxDepth` is not defensive redundancy: pids get reused,
    /// and a reused ppid cycle would make this loop forever.
    public static func chain(from pid: Int32, in tree: [Int32: ProcessFacts],
                             maxDepth: Int = 32) -> [ProcessFacts] {
        var out: [ProcessFacts] = []
        var current = pid
        while out.count < maxDepth, let facts = tree[current] {
            out.append(facts)
            guard facts.ppid > 1 else { break }
            current = facts.ppid
        }
        return out
    }

    /// Only counts as tmux if the command line's **executable file name** is tmux — `node tmuxy.js` doesn't count.
    public static func isTmuxServer(_ facts: ProcessFacts) -> Bool {
        let executable = facts.command.split(separator: " ").first ?? ""
        let name = executable.split(separator: "/").last ?? executable
        return name == "tmux"
    }
}
