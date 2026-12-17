import Foundation
import Testing
@testable import TmuxCore

@Suite("tmux discovery and version gating")
struct DiscoveryTests {
    @Test("Finds tmux and parses the version")
    func findsTmuxAndParsesVersion() throws {
        let install = try TmuxDiscovery.find()
        #expect(FileManager.default.isExecutableFile(atPath: install.path))
        #expect(!install.version.isEmpty)
        #expect(install.isSupported, "tmux \(install.version) is below the minimum supported version 3.3")
    }

    // Measured on the dev machine as "3.6a" — a letter suffix must not break the numeric comparison.
    @Test("Version comparison tolerates letter suffixes", arguments: [
        ("3.6a", true), ("3.3", true), ("4.0", true),
        ("3.2a", false), ("2.8", false),
    ])
    func versionComparisonHandlesLetterSuffix(version: String, supported: Bool) {
        #expect(TmuxDiscovery.isSupported(version: version) == supported)
    }
}
