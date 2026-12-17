import Foundation

/// Reconstructs argv from the process table into what the user originally typed (spec §4.3).
///
/// Measured: `pnpm dev` is `node /Users/…/.nvm/versions/node/v22.22.3/bin/pnpm dev` in the process table,
/// and re-running it verbatim would pin the node version. The rule: `argv[0]` is an interpreter, `argv[1]` is an absolute path,
/// and looking up the program name with **this process's own PATH**, the first matching directory is the one containing `argv[1]`;
/// then it is reduced to "program name + the remaining arguments".
public enum CommandNormalizer {
    public static let interpreters: Set<String> = [
        "node", "python", "python3", "ruby", "perl", "bun", "deno", "bash", "sh", "zsh",
    ]

    /// - Parameter isExecutable: injected filesystem query, so tests don't touch the disk.
    public static func normalize(_ argv: [String], path: String?,
                                 isExecutable: (String) -> Bool = {
                                     FileManager.default.isExecutableFile(atPath: $0)
                                 }) -> [String] {
        guard argv.count >= 2,
              interpreters.contains((argv[0] as NSString).lastPathComponent),
              argv[1].hasPrefix("/"), let path else { return argv }
        let directory = (argv[1] as NSString).deletingLastPathComponent
        let name = (argv[1] as NSString).lastPathComponent
        guard let hit = path.split(separator: ":").map(String.init)
                .first(where: { isExecutable($0 + "/" + name) }),
              (hit as NSString).standardizingPath == (directory as NSString).standardizingPath
        else { return argv }
        return [name] + argv.dropFirst(2)
    }

    /// Joins pipeline members into one command line that can be re-run as is: members are joined with ` | `, each argument quoted as needed.
    /// Without quoting, `bash -c 'echo hi'` would become `bash -c echo hi`, which re-runs as a different command.
    public static func commandLine(_ members: [[String]]) -> String {
        members.map { $0.map(ShellQuoting.quote).joined(separator: " ") }.joined(separator: " | ")
    }
}

public enum ShellQuoting {
    private static let safe = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")

    /// Arguments made only of safe characters are output as is; otherwise wrapped in single quotes, with `'` inside written as `'\''`.
    public static func quote(_ word: String) -> String {
        guard !word.isEmpty else { return "''" }
        if word.unicodeScalars.allSatisfy(safe.contains) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}
