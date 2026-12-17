import Foundation

/// Redaction before writing to disk (spec §10). argv is visible on this machine through `ps` anyway, but once written to a file
/// (the file may also be symlinked into a dotfiles repo) it becomes long-term exposure. Matching values are replaced with a placeholder,
/// and the entry is marked "needs completion" and can't be launched until completed.
///
/// The word list is data and can be extended. No regex: the rules are all "the argument name contains a certain word", and in Swift 6
/// `Regex` is not Sendable and can't be put in a static constant.
public enum SecretRedactor {
    public static let placeholder = "‹需补全›"
    /// Compared after removing `-` and `_` and lowercasing, so `api-key`, `api_key` and `apikey` all match.
    /// Does not include a bare `auth`: `--auth-mode=basic` must not be hit by mistake.
    static let secretWords = ["token", "secret", "password", "passwd", "apikey", "accesskey",
                              "privatekey", "credential"]
    static let passwordFlagTools: Set<String> = ["mysql", "mysqladmin", "mysqldump", "sshpass"]

    public static func redact(_ argv: [String]) -> (argv: [String], redacted: Bool) {
        var out = argv
        var changed = false
        let tool = argv.first.map { ($0 as NSString).lastPathComponent } ?? ""
        var index = 1
        while index < out.count {
            let word = out[index]
            if word.hasPrefix("-"), let equals = word.firstIndex(of: "="), isSecretName(word[..<equals]) {
                out[index] = String(word[...equals]) + placeholder
                changed = true
            } else if word.hasPrefix("--"), isSecretName(Substring(word)), index + 1 < out.count,
                      !out[index + 1].hasPrefix("-") {
                out[index + 1] = placeholder
                changed = true
                index += 1
            } else if passwordFlagTools.contains(tool), word.hasPrefix("-p"), word.count > 2 {
                out[index] = "-p" + placeholder
                changed = true
            } else if tool == "sshpass", word == "-p", index + 1 < out.count {
                out[index + 1] = placeholder
                changed = true
                index += 1
            } else if let masked = maskURLPassword(word) {
                out[index] = masked
                changed = true
            }
            index += 1
        }
        return (out, changed)
    }

    static func isSecretName(_ flag: Substring) -> Bool {
        let name = flag.drop { $0 == "-" }.lowercased()
            .replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "")
        return secretWords.contains { name.contains($0) }
    }

    /// The password in `scheme://user:password@host…` is replaced with the placeholder; returns nil when there is no `user:password@` part.
    static func maskURLPassword(_ word: String) -> String? {
        guard let scheme = word.range(of: "://") else { return nil }
        let rest = word[scheme.upperBound...]
        guard let at = rest.firstIndex(of: "@") else { return nil }
        let userInfo = rest[..<at]
        guard !userInfo.contains("/"), let colon = userInfo.firstIndex(of: ":") else { return nil }
        return String(word[..<word.index(after: colon)]) + placeholder + String(word[at...])
    }
}
