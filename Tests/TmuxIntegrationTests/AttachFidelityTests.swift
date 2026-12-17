import Testing
import Foundation
@testable import TmuxCore
@testable import TmuxRender

/// Gate 2: when attached to a running TUI, the screen must match direct rendering cell by cell.
extension IntegrationSuite {
  @Suite("Gate 2 golden fidelity")
  @MainActor
  struct AttachFidelityTests {
    private func scenarioPath(_ name: String) throws -> String {
        let path = FileManager.default.currentDirectoryPath + "/scripts/tui-scenarios/\(name)"
        // // Swift Testing has no mechanism for "skip from inside a helper function". A missing script really is a problem
        // // (the tests weren't run from the repository root), and failing explicitly is more useful than skipping silently.
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw HarnessError.missingScenario(path)
        }
        return path
    }

    /// The marker takes the text of "the last cell-changing step of the script", for the reason see
    /// `GoldenFidelityHarness.waitForMarker`. After `reverse done`, `vim-session.sh` has only
    /// three control sequences left — mouse mode, hide cursor, cursor positioning —
    /// none of which changes cell content, so once this line has arrived the screen has settled.
    @Test func alternateScreenTUIFidelity() async throws {
        let result = try await GoldenFidelityHarness.compare(
            scenario: try scenarioPath("vim-session.sh"), marker: "reverse done")
        #expect(result.passes, """
        alt-screen scenario fidelity failure:
        \(result.report)

        --- direct ---
        \(result.directText)
        --- via tmux ---
        \(result.tmuxText)
        """)
    }

    /// Primary-screen scenario, one compare asserts two things:
    /// 1. characters match cell by cell (`passes` only looks at character-level differences);
    /// 2. attribute (color / reverse video) differences are reported separately: right characters with wrong colors is a different kind of problem
    ///    (formerly colourAttributesSurvive, which ran the same scenario as this test; merging saves one compare run).
    @Test func primaryScreenTUIFidelity() async throws {
        let result = try await GoldenFidelityHarness.compare(
            scenario: try scenarioPath("htop-like.sh"), marker: "progress: [####")
        #expect(result.passes, """
        primary-screen scenario fidelity failure:
        \(result.report)

        --- direct ---
        \(result.directText)
        --- via tmux ---
        \(result.tmuxText)
        """)
        let attributeOnly = result.diffs.filter { $0.expected == $0.actual }
        #expect(attributeOnly.isEmpty, "characters match but \(attributeOnly.count) attribute(s) lost: \(attributeOnly.prefix(8))")
    }
}
}
