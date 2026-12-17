import Foundation

/// Built-in rules and the age threshold (spec §4.1 item 4, §5.1).
public enum AdmissionPolicy {
    /// Useful processes split into two groups: exit within seconds (add those by hand) or run for hours (6 measured at 7–80 hours).
    /// Between 10 and 30 seconds is mostly installs and builds, so filtering that range costs nothing.
    public static let minimumAgeSeconds: TimeInterval = 30

    /// Only programs that are "never a service". Whether `ssh`, `claude` etc. are excluded is the user's call (the slice-4 rules).
    public static let excludedPrograms: Set<String> = [
        "vim", "nvim", "vi", "nano", "emacs", "less", "more", "most", "man",
        "top", "htop", "btop", "tmux", "screen",
    ]
    /// These interpreters are a REPL when run alone without a script.
    public static let replInterpreters: Set<String> = [
        "python", "python3", "node", "irb", "ruby", "bun", "deno", "lua", "perl",
    ]

    /// Commands that change files or processes once: they run long only because of volume (measured: `rm -rf ~/Library/Developer/XCTestDevices/…`
    /// was collected 18 times, over 10k characters each). Re-running them is never what the user wants, and a run button for them in the list is dangerous.
    public static let destructivePrograms: Set<String> = [
        "rm", "rmdir", "unlink", "srm", "shred", "mv", "cp", "dd", "truncate", "kill", "pkill", "killall",
    ]
    /// Prefixes that only change "how to run": judge by the program after them (`sudo rm -rf …` counts as `rm`).
    static let wrappers: Set<String> = ["sudo", "doas", "nohup", "time", "env", "nice", "command", "exec"]

    /// Judged by the first pipeline member.
    public static func isBuiltinExcluded(_ firstMember: [String]) -> Bool {
        let argv = unwrapped(firstMember)
        guard let program = argv.first.map({ ($0 as NSString).lastPathComponent }) else {
            return true
        }
        if excludedPrograms.contains(program) || destructivePrograms.contains(program) { return true }
        return replInterpreters.contains(program) && argv.dropFirst().allSatisfy { $0.hasPrefix("-") }
    }

    public static func isDestructive(_ firstMember: [String]) -> Bool {
        unwrapped(firstMember).first.map { destructivePrograms.contains(($0 as NSString).lastPathComponent) } ?? false
    }

    /// Strips prefix programs, their options (`-n`) and `env` assignments (`FOO=1`). An option that takes an argument (`sudo -u bob`)
    /// makes the argument look like the program name; that only means "not excluded", falling back to collecting it, never a wrong deletion.
    static func unwrapped(_ argv: [String]) -> [String] {
        var rest = argv[...]
        while let head = rest.first, wrappers.contains((head as NSString).lastPathComponent) {
            rest = rest.dropFirst().drop { $0.hasPrefix("-") || $0.contains("=") }
        }
        return Array(rest)
    }

    /// Age threshold for new entries. Existing entries ignore it; `ObservationLedger` decides when to apply it.
    public static func isOldEnough(startedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(startedAt) >= minimumAgeSeconds
    }
}

extension CommandBookDocument {
    /// On load, purge destructive commands collected by older versions (`AdmissionPolicy.destructivePrograms`).
    ///
    /// "Never delete" (spec D5) is about commands the user may still need; these should never have been collected, and the user can't
    /// delete them all either (they can only be hidden and stay in the file; measured: 18 entries took 90% of a 423KB file).
    /// Entries the user pinned, edited or added by hand are left alone: that is explicit intent.
    public mutating func dropDestructiveEntries() {
        let pinnedIDs = Set(pinned)
        let dropped = Set(entries.filter { entry in
            entry.origin != .manual && entry.editedAt == nil && !pinnedIDs.contains(entry.id)
                && AdmissionPolicy.isDestructive(Self.firstMember(of: entry.observed.command))
        }.map(\.id))
        guard !dropped.isEmpty else { return }
        entries.removeAll { dropped.contains($0.id) }
        hidden.removeAll { dropped.contains($0) }
        running.runs.removeAll { dropped.contains($0.entryID) }
        running.lost.removeAll { dropped.contains($0.entryID) }
        projects = projects.map { project in
            var project = project
            project.items.removeAll { dropped.contains($0.entryID) }
            return project
        }
    }

    /// Command line from the observation key (`CommandNormalizer.commandLine`) → word of the first pipeline member, quotes stripped.
    /// Only used to recognize the program name; no need to fully reverse shell quoting.
    static func firstMember(of command: String) -> [String] {
        command.split(separator: " ").prefix { $0 != "|" }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) }
    }
}
