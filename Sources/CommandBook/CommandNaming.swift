import Foundation

/// Display name of a command in the runbook (spec 2026-10-22-imux-runbook-scopes-design §4). Pure functions.
///
/// Of 44 visible commands only 2 have a user-given name (measured 2026-10-22): the name must be derivable automatically, users won't maintain it
/// (the "three zeros" of command-book spec §1). The derivation looks only at the command itself: the program plus the one or two arguments it recognizes.
public enum CommandNaming {
    static let maxLength = 48

    public static func displayName(for entry: CommandEntry) -> String {
        if let title = entry.title?.trimmingCharacters(in: .whitespaces), !title.isEmpty { return title }
        return displayName(command: entry.command)
    }

    public static func displayName(command: String) -> String {
        var words = split(command)
        while let first = words.first, isPrefixWord(first) { words.removeFirst() }
        guard let head = words.first else { return command }
        let program = basename(head)
        let rest = Array(words.dropFirst())
        var name: String
        switch program {
        case "ssh", "mosh":
            name = sshName(program: program, rest)
        case "bash", "sh", "zsh", "fish":
            name = arguments(rest).first.map(basename) ?? program
        case "node", "python", "python3", "ruby", "perl", "deno", "tsx", "ts-node", "php":
            name = ([program] + arguments(rest).prefix(1).map(basename)).joined(separator: " ")
        default:
            let found = ports(rest, program: program)
            name = ([program] + arguments(rest).filter { !found.contains($0) }.prefix(2).map(basename)).joined(separator: " ")
        }
        if let port = ports(rest, program: program).first, !name.contains(port) { name += " :\(port)" }
        return name.count > maxLength ? String(name.prefix(maxLength - 1)) + "…" : name
    }

    // MARK: - Rules

    /// `VAR=value`, `sudo`, `env`, `exec`, `nohup`, `time`: not the program itself.
    private static func isPrefixWord(_ word: String) -> Bool {
        ["sudo", "env", "exec", "nohup", "time"].contains(word)
            || (word.contains("=") && !word.hasPrefix("-") && !word.hasPrefix("=") && word.first.map { !$0.isNumber } == true)
    }

    /// Arguments: not an option, not `k=v` (things like `--env-file=x`).
    private static func arguments(_ words: [String]) -> [String] {
        words.filter { !$0.hasPrefix("-") && !$0.contains("=") && !$0.isEmpty }
    }

    /// ssh: target host (without `user@`); with a remote command add "· name of the remote command", with port forwarding add "-L local port".
    /// The same host often has several entries (measured 2026-10-22: 4 on one machine: install certificate, tunnel, install tailscale, start tailscale),
    /// and the hostname alone can't tell them apart.
    private static func sshName(program: String, _ words: [String]) -> String {
        let takesValue: Set<String> = ["-i", "-p", "-l", "-o", "-F", "-J", "-L", "-R", "-D", "-b", "-c", "-E", "-e",
                                       "-m", "-O", "-Q", "-S", "-W", "-w", "-B"]
        var forwards: [String] = []
        var index = 0
        while index < words.count {
            let word = words[index]
            if takesValue.contains(word) {
                if ["-L", "-R", "-D"].contains(word), index + 1 < words.count,
                   let port = words[index + 1].split(separator: ":").first(where: { $0.allSatisfy(\.isNumber) }) {
                    forwards.append("\(word) \(port)")
                }
                index += 2
                continue
            }
            if word.hasPrefix("-") { index += 1; continue }
            var name = "\(program) \(word.split(separator: "@").last.map(String.init) ?? word)"
            if let first = forwards.first { name += " \(first)" }
            let remote = words[(index + 1)...].joined(separator: " ")
            if let segment = firstSegment(remote) { name += " · " + displayName(command: segment) }
            return name
        }
        return program
    }

    /// First segment of the remote command (before `&&`, `;`, `|`); nil if empty.
    private static func firstSegment(_ command: String) -> String? {
        var end = command.endIndex
        for separator in ["&&", ";", "|"] {
            if let range = command.range(of: separator), range.lowerBound < end { end = range.lowerBound }
        }
        let segment = command[..<end].trimmingCharacters(in: .whitespaces)
        return segment.isEmpty ? nil : segment
    }

    /// Port-like argument: a number after `-p` / `--port`, or a lone number in 1024–65535 (`ngrok http 13000`).
    /// Below 1024 and programs like `sleep 900` where the number is seconds don't count: a name like "sleep :900" would be wrong;
    /// ssh's `-p` is the remote sshd port, not a service started locally, so it doesn't count either.
    private static func ports(_ words: [String], program: String) -> [String] {
        guard !["sleep", "timeout", "wait", "seq", "head", "tail", "kill", "ssh", "mosh"].contains(program) else { return [] }
        let flags: Set<String> = ["-p", "-P", "--port", "--listen"]
        return words.indices.compactMap { index in
            let word = words[index]
            guard !word.isEmpty, word.allSatisfy(\.isNumber), let value = Int(word), (1...65535).contains(value) else { return nil }
            let afterFlag = index > 0 && flags.contains(words[index - 1])
            return afterFlag || value >= 1024 ? word : nil
        }
    }

    private static func basename(_ word: String) -> String {
        guard word.contains("/") else { return word }
        let last = (word as NSString).lastPathComponent
        return last.isEmpty ? word : last
    }

    /// Split into words by shell rules: single quotes literal, backslash recognized inside double quotes, outside quotes a backslash escapes the next character.
    /// Only for deriving names, not byte-for-byte equal to the shell (no variable or glob expansion).
    static func split(_ command: String) -> [String] {
        var words: [String] = []
        var current = ""
        var inWord = false
        var quote: Character?
        var escaped = false
        for char in command {
            if escaped { current.append(char); escaped = false; inWord = true; continue }
            switch (quote, char) {
            case (nil, "\\"), ("\"", "\\"): escaped = true
            case (nil, "'"), (nil, "\""): quote = char; inWord = true
            case let (q?, c) where c == q: quote = nil
            case (nil, " "), (nil, "\t"), (nil, "\n"):
                if inWord { words.append(current); current = ""; inWord = false }
            default: current.append(char); inWord = true
            }
        }
        if inWord { words.append(current) }
        return words
    }
}

extension CommandCatalog.Row {
    /// The runbook's "Name" column: the user-given name, otherwise derived from the command (`CommandNaming`).
    public var displayName: String { CommandNaming.displayName(for: entry) }
}
