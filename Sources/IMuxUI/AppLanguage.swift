import AppKit

/// UI language: follow system / each supported language (spec 2026-10-16-imux-localization-design §7 phase 3). Chosen in Settings "General → Language".
///
/// It writes this app domain's `AppleLanguages` — the same key System Settings "Language & Region › Apps" writes when you pick a per-app language, so the two stay interoperable;
/// "Follow System" = delete it. Foundation reads it only at launch, so a change takes effect after a restart.
public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system = ""
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    public var id: String { rawValue }

    /// A language name is written in its own language (English / 中文（简体）) and is not translated with the UI language: someone who cannot read the current UI can still find their own language.
    var title: String {
        guard self != .system else { return L10n.tr("System", comment: "Language option: follow the system") }
        return Locale(identifier: rawValue).localizedString(forIdentifier: rawValue) ?? rawValue
    }

    static let defaultsKey = "AppleLanguages"

    /// The choice stored in this app domain. Look at this domain only: `UserDefaults.object(forKey:)` falls through to the global domain's system language list.
    static func stored(in defaults: UserDefaults, bundleID: String?) -> AppLanguage {
        guard let bundleID, let first = (defaults.persistentDomain(forName: bundleID)?[defaultsKey] as? [String])?.first
        else { return .system }
        return allCases.first { $0 != .system && first.lowercased().hasPrefix($0.rawValue.lowercased()) } ?? .system
    }

    /// The language this process is actually using (the one the resource bundle picked by priority). Not the stored setting: argument-domain
    /// values such as the command-line `-AppleLanguages` override this app domain (user screenshot, 10-17: picked Chinese, UI still English, and no restart prompt).
    static func effective(in bundle: Bundle) -> AppLanguage {
        match(bundle.preferredLocalizations.first)
    }

    /// Which language "Follow System" would land on right now: the intersection of the system language list and the languages we support.
    static func systemResolved(in bundle: Bundle, globalDefaults: UserDefaults) -> AppLanguage {
        let preferences = globalDefaults.persistentDomain(forName: UserDefaults.globalDomain)?[defaultsKey] as? [String] ?? []
        return match(Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: preferences).first)
    }

    /// Which language this choice actually uses (`system` when following the system).
    func resolved(system: AppLanguage) -> AppLanguage { self == .system ? system : self }

    /// SwiftPM lowercases the `.lproj` name (`zh-hans`), so comparison is case-insensitive.
    private static func match(_ localization: String?) -> AppLanguage {
        guard let localization = localization?.lowercased() else { return .english }
        return allCases.first { $0 != .system && localization.hasPrefix($0.rawValue.lowercased()) } ?? .english
    }

    func store(in defaults: UserDefaults) {
        if self == .system { defaults.removeObject(forKey: Self.defaultsKey) } else { defaults.set([rawValue], forKey: Self.defaultsKey) }
    }
}

/// Reopens itself after quitting ("Restart Now" after a language change). Goes through a normal Quit: `applicationWillTerminate` has to put the tmux options back,
/// and the sessions live in tmux, so a restart does not interrupt them. Waits up to 30 seconds for the old process to exit, then gives up (no resident waiting process is left behind).
@MainActor
enum AppRelaunch {
    static func relaunch() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = "for _ in $(seq 150); do kill -0 \(pid) 2>/dev/null || { open \"$0\"; exit 0; }; sleep 0.2; done"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, Bundle.main.bundlePath]
        guard (try? process.run()) != nil else { return }
        NSApp.terminate(nil)
    }
}
