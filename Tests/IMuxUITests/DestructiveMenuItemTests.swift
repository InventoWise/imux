import AppKit
import Testing
@testable import IMuxUI

@Suite("dangerous items of the native menu")
@MainActor
struct DestructiveMenuItemTests {
    private final class Log { var killed = 0 }

    @Test("items marked destructive are replaced with a custom-drawn view (red text, light red hover background), the action stays attached — keyboard ↩ goes through it; other items unchanged")
    func destructiveItemIsSelfDrawn() throws {
        let log = Log()
        let menu = BlockMenuItem.nsMenu([
            BlockMenuItem(title: "Rename…", icon: "pencil") {},
            .separator,
            BlockMenuItem(title: "Kill Session…", destructive: true, icon: "xmark.circle") { log.killed += 1 },
        ])
        #expect(menu.items[0].view == nil)
        let kill = try #require(menu.items.last)
        #expect(kill.view is DestructiveMenuItemView)
        #expect(kill.view?.frame.height == DestructiveMenuItemView.rowHeight)
        #expect(kill.action == #selector(MenuActionTarget.run))
        (kill.representedObject as? MenuActionTarget)?.run()
        #expect(log.killed == 1)
    }
}
