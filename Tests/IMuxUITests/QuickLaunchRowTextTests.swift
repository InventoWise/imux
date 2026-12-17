import CommandBook
import Foundation
import Testing
@testable import IMuxUI

@Suite("Quick launch row: full-text help and accessibility text")
@MainActor
struct QuickLaunchRowTextTests {
    private func row(runCount: Int, status: CommandCatalog.Status, pinned: Bool) -> CommandCatalog.Row {
        let t = Date(timeIntervalSince1970: 1_789_800_000)
        let entry = CommandEntry(id: UUID(), command: "pnpm dev", cwd: "/Users/u/p/api",
                                 observed: ObservedKey(command: "pnpm dev", cwd: "/Users/u/p/api"),
                                 origin: .manual, needsCompletion: false, firstSeenAt: t, lastSeenAt: t,
                                 runCount: runCount, lastRun: nil)
        return CommandCatalog.Row(entry: entry, isPinned: pinned, status: status, project: "api")
    }

    @Test("Hover help gives the full command and directory; says so plainly when never run")
    func helpText() {
        let text = QuickLaunchRow.helpText(row(runCount: 0, status: .idle, pinned: false))
        #expect(text.contains("pnpm dev") && text.contains("/Users/u/p/api"))
        #expect(text.contains("Never run"))
        #expect(QuickLaunchRow.helpText(row(runCount: 3, status: .idle, pinned: false)).contains("Ran 3 times"))
    }

    @Test("Accessibility: a row reads as \"command, project, status\"")
    func accessibilityText() {
        #expect(QuickLaunchRow.accessibilityText(
            row(runCount: 1, status: .runningInTmux(session: "s", window: "w"), pinned: true))
            == "pnpm dev, api, Running, Pinned")
        #expect(QuickLaunchRow.accessibilityText(row(runCount: 1, status: .idle, pinned: false))
            == "pnpm dev, api")
    }
}
