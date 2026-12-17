import Foundation

/// Localization entry point for this module's UI text (spec 2026-10-16-imux-localization-design §3).
/// Text uses the English original as the key, with Chinese in `Localization/Localizable.xcstrings`; after editing the catalog run `scripts/compile-strings.sh`.
enum L10n {
    /// Resource bundle. Do not use SwiftPM's generated `Bundle.module`: it only looks at the `.app` root and the absolute build-directory path,
    /// and crashes outright when the bundle sits in `Contents/Resources` (the location signing requires), and also on another machine (spec §6 finding 2).
    static let bundle: Bundle = Bundle.main.resourceURL
        .flatMap { Bundle(url: $0.appendingPathComponent("iMux_IMuxUI.bundle")) } ?? .module

    /// Display language. Plural rules are taken from it: in processes with no `.app` main bundle (tests, command line) no locale is passed,
    /// so English plurals do not take effect ("1 commands", spec §6 finding 3).
    static let language = Locale(identifier: bundle.preferredLocalizations.first ?? "en")

    static func tr(_ key: String.LocalizationValue, comment: StaticString? = nil) -> String {
        String(localized: key, bundle: bundle, locale: language, comment: comment)
    }

    /// Fetch text for a specific language: used by tests to spot-check Chinese. Reads that language's `.lproj` directly: the test process only recognizes the development language,
    /// and `LocalizedStringResource` with `locale` set cannot fetch Chinese either (measured 10-16). SwiftPM lowercases the directory name.
    static func tr(key: String, language identifier: String, _ arguments: any CVarArg...) -> String {
        let lproj = [identifier, identifier.lowercased()]
            .compactMap { bundle.url(forResource: $0, withExtension: "lproj") }.first
        guard let lproj, let table = Bundle(url: lproj) else { return key }
        let format = table.localizedString(forKey: key, value: key, table: nil)
        return arguments.isEmpty ? format : String(format: format, locale: Locale(identifier: identifier), arguments: arguments)
    }
}
