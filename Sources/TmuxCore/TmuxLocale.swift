import Foundation

/// Give the tmux child process **that we spawn ourselves** a UTF-8 character-encoding locale.
///
/// Why it is needed: tmux format expansion (`#{window_name}`, `#{pane_title}`,
/// `#{pane_current_path}`, all of them) decides based on whether the **client that issued the command** declared UTF-8
/// whether to output the bytes as they are or to vis every non-ASCII byte into `_`. Measured (same server,
/// same already-stored Chinese name):
///
/// ```text
/// client declaring UTF-8 reads #{window_name} → 编辑器
/// client not declaring reads the same field   → ______
/// ```
///
/// And the environment of a macOS GUI app (launched from Finder / Dock) usually has not even `LANG` —
/// so after the user renames a tab to Chinese the UI shows a row of underscores. The write side is fine: a C-locale
/// client still stores the Chinese bytes verbatim in tmux; only the read side was ever broken.
///
/// **It only affects the tmux client process we spawn**, and does not touch the user's shell or write any
/// config file. These variables also do not flow into the programs in the panes: tmux copies only the variables listed in `update-environment`
/// (`DISPLAY` / `SSH_AUTH_SOCK` etc., no `LC_*` / `LANG`) from the
/// client into a new pane, and the rest of the pane's environment is inherited from the **tmux server**. Verified by measurement.
/// The only exception is "this client of ours started the server itself" — the server inherits our whole
/// environment, and every pane afterwards carries it. The command book's "start from scratch" (`TmuxBootstrap`,
/// spec 2026-09-17 §7.4) starts the server itself and deliberately runs with the environment patched by this function:
/// the new server and all later panes carry the UTF-8 `LC_CTYPE`, which is exactly the desired result —
/// otherwise, launched from the Dock, all panes would be under the C locale.
public enum TmuxLocale {
    /// The value patched in. `en_US.UTF-8` is chosen deliberately: it reliably exists on macOS (`C.UTF-8` also exists
    /// on recent macOS, but the minimum macOS version in which it entered the system is unconfirmed, and this package's floor is macOS 14).
    /// And we patch only the `LC_CTYPE` category — it governs character encoding and classification, not
    /// language, time or number formats, which is the smallest blast radius that achieves the goal.
    public static let fallbackCType = "en_US.UTF-8"

    /// The order in which tmux decides whether a client can display UTF-8 (`client.c`, consistent with POSIX's rules for `LC_*`):
    /// `LC_ALL` → `LC_CTYPE` → `LANG`, take the first **non-empty** one,
    /// and see whether it contains `UTF-8` / `UTF8` (case-insensitive).
    private static let ctypeKeysInPriorityOrder = ["LC_ALL", "LC_CTYPE", "LANG"]

    /// Resolve the value that actually takes effect, in tmux's order.
    static func effectiveCType(in environment: [String: String]) -> String? {
        for key in ctypeKeysInPriorityOrder {
            if let value = environment[key], !value.isEmpty { return value }
        }
        return nil
    }

    /// Consistent with tmux's criterion: `strcasestr(value, "UTF-8") || strcasestr(value, "UTF8")`.
    static func declaresUTF8(_ value: String) -> Bool {
        let upper = value.uppercased()
        return upper.contains("UTF-8") || upper.contains("UTF8")
    }

    /// Return an environment that "tmux resolves as UTF-8", with as few changes as possible.
    ///
    /// When the user already has a UTF-8 locale, **do not change a single byte** — overriding with
    /// `en_US.UTF-8` would replace the language too, which is not what we want; we only want the character encoding.
    public static func utf8Hardened(_ environment: [String: String]) -> [String: String] {
        var hardened = environment
        // `LC_ALL` is a blunt instrument that overrides everything: when it is not UTF-8, no amount of patching `LC_CTYPE` helps
        // (measured: with `LC_ALL=C LC_CTYPE=en_US.UTF-8` the read-back is still underscores).
        // The way to make it step aside is to **delete** it rather than rewrite it to UTF-8: after deleting, the language is still determined by the user's
        // `LANG`, whereas rewriting would change the language to English too, with a far larger blast radius than the encoding itself.
        if let all = hardened["LC_ALL"], !all.isEmpty, !declaresUTF8(all) {
            hardened.removeValue(forKey: "LC_ALL")
        }
        if let effective = effectiveCType(in: hardened), declaresUTF8(effective) {
            return hardened     // it already resolves to UTF-8; stop here
        }
        hardened["LC_CTYPE"] = fallbackCType
        return hardened
    }
}
