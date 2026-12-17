import Foundation
import Testing
@testable import IMuxUI

/// Localization guards (spec 2026-10-16-imux-localization-design §5): catalogs fully translated, generated artifacts match the catalog,
/// migrated files no longer hardcode Chinese. The display language of the test process is naturally English (spec §6 finding 4).
@Suite("localization guard")
struct LocalizationTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Published translation languages, consistent with `CFBundleLocalizations` in `make-app.sh` (English is the development language, needs no translation).
    private static let shippedTranslations = ["zh-Hans"]

    /// Categories not translated (spec §3): whole files exempted, each with its reason. All other Sources must not hardcode Chinese.
    private static let exemptPaths = [
        "Sources/IMuxSpikeCLI/",            // Phase 0 protocol probe, a command line tool for developers' own use
        "Sources/TmuxTestSupport/",         // only for tests
        "Sources/TmuxCore/TmuxCommandQueue.swift",   // only os_log (multi-line arguments, cannot be recognized line by line)
        "Sources/TmuxCore/TmuxControlClient.swift",  // only os_log
        "Sources/IMuxUI/ShellIntegration.swift",     // marker lines written into the user's rc and hook files: changing them makes installed hooks unrecognizable
        "Sources/CommandBook/SecretRedactor.swift",  // the placeholder "‹需补全›" is stored in the command notebook file, it is data
    ]

    /// Line-level exemptions: logs, assertions, developer errors, not shown to end users.
    private static let exemptLinePattern = #"logger\.|fatalError\(|precondition\(|debugDescription:|^\s*print\("#

    private static func catalogs() throws -> [URL] {
        let sources = root.appendingPathComponent("Sources")
        return try FileManager.default.contentsOfDirectory(atPath: sources.path).sorted().compactMap { target in
            let url = sources.appendingPathComponent("\(target)/Localization/Localizable.xcstrings")
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    @Test("every key in every catalog is translated into all published languages")
    func catalogsAreComplete() throws {
        let catalogs = try Self.catalogs()
        #expect(catalogs.count >= 2)
        for catalog in catalogs {
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any]
            let strings = try #require(json?["strings"] as? [String: [String: Any]])
            for language in Self.shippedTranslations {
                let missing = strings.filter { _, entry in
                    let localization = (entry["localizations"] as? [String: Any])?[language]
                    return !Self.isTranslated(localization)
                }.keys.sorted()
                #expect(missing.isEmpty, "\(catalog.path) is missing \(language): \(missing)")
            }
        }
    }

    /// stringUnit is translated, or all variants are.
    private static func isTranslated(_ node: Any?) -> Bool {
        guard let node = node as? [String: Any] else { return false }
        if let unit = node["stringUnit"] as? [String: Any] { return unit["state"] as? String == "translated" }
        guard let variations = node["variations"] as? [String: [String: Any]], !variations.isEmpty else { return false }
        return variations.values.allSatisfy { cases in !cases.isEmpty && cases.values.allSatisfy(isTranslated) }
    }

    @Test("the .lproj artifacts in the repo match the catalogs (after changing a catalog run scripts/compile-strings.sh)")
    func compiledResourcesAreCurrent() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("imux-strings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let process = Process()
        process.executableURL = Self.root.appendingPathComponent("scripts/compile-strings.sh")
        process.arguments = [out.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "compile-strings.sh failed (needs Xcode's xcstringstool)")
        for catalog in try Self.catalogs() {
            let target = catalog.deletingLastPathComponent().deletingLastPathComponent()
            let fresh = out.appendingPathComponent(target.lastPathComponent)
            let committed = target.appendingPathComponent("Resources")
            let freshFiles = try Self.files(under: fresh)
            #expect(freshFiles == (try Self.files(under: committed)), "\(target.lastPathComponent): the file lists of the artifacts differ")
            for file in freshFiles {
                #expect(try Data(contentsOf: fresh.appendingPathComponent(file))
                            == Data(contentsOf: committed.appendingPathComponent(file)),
                        "\(target.lastPathComponent)/Resources/\(file) is stale, run scripts/compile-strings.sh")
            }
        }
    }

    private static func files(under directory: URL) throws -> [String] {
        let enumerator = FileManager.default.enumerator(atPath: directory.path)
        var files: [String] = []
        while let path = enumerator?.nextObject() as? String {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: directory.appendingPathComponent(path).path, isDirectory: &isDirectory)
            if !isDirectory.boolValue { files.append(path) }
        }
        return files.sorted()
    }

    @Test("there is no more Chinese inside quotes in Sources (except comments, logs and untranslated categories)")
    func noHardcodedChinese() throws {
        // The Han ranges are spelled out, not `\p{Han}`: in Swift it is computed by Script_Extensions and counts the interpunct "·" too.
        let literal = try Regex(#""[^"\n]*[\x{4E00}-\x{9FFF}][^"\n]*""#)
        let exemptLine = try Regex(Self.exemptLinePattern)
        let sources = Self.root.appendingPathComponent("Sources")
        let enumerator = FileManager.default.enumerator(atPath: sources.path)
        var checked = 0
        while let relative = enumerator?.nextObject() as? String {
            let path = "Sources/" + relative
            guard path.hasSuffix(".swift"), !Self.exemptPaths.contains(where: { path.hasPrefix($0) }) else { continue }
            checked += 1
            let text = try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("//"), !line.contains(exemptLine) else { continue }
                if line.contains(literal) { Issue.record("\(path):\(index + 1) hardcodes Chinese: \(line)") }
            }
        }
        #expect(checked > 100)
    }

    @Test("only L10n.swift in Sources touches Bundle.module (it cannot find the resource bundle inside the .app)")
    func noDirectBundleModule() throws {
        let sources = Self.root.appendingPathComponent("Sources")
        let enumerator = FileManager.default.enumerator(atPath: sources.path)
        while let path = enumerator?.nextObject() as? String {
            guard path.hasSuffix(".swift"), !path.hasSuffix("/L10n.swift") else { continue }
            let text = try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)
            #expect(!text.contains("Bundle.module"), "Sources/\(path) uses Bundle.module directly, use L10n instead")
        }
    }

    @Test("Chinese spot check: settings page title, Shell integration status, list separator")
    func chineseSpotCheck() {
        #expect(L10n.tr(key: "Settings", language: "zh-Hans") == "设置")
        #expect(L10n.tr(key: "Not enabled", language: "zh-Hans") == "未接入")
        #expect(L10n.tr(key: ", ", language: "zh-Hans") == "、")
        #expect(L10n.tr("Settings") == "Settings")
    }
}
