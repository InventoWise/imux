import CommandBook
import Foundation
import Testing
@testable import IMuxUI

private struct NoProcessProbe: ProcessProbe {
    func summaries() throws -> [ProcessSummary] { [] }
    func details(pid: Int32) -> ProcessDetails? { nil }
}

@Suite("Project launch: skip items already running")
@MainActor
struct ProjectLaunchTests {
    let now = Date(timeIntervalSince1970: 1_789_900_000)

    @Test("Items already running: cannot be launched, not counted in \"Start All\"")
    func alreadyRunningIsSkipped() {
        let a = RestartOffer.Item(entryID: UUID(), command: "pnpm dev", cwd: "/p", session: nil, window: nil,
                                  needsCompletion: false)
        let b = RestartOffer.Item(entryID: UUID(), command: "ngrok http 3000", cwd: "/p", session: nil, window: nil,
                                  needsCompletion: false)
        let offer = RestartOffer(items: [a, b], headline: "Start project “全套”", staleNote: nil, newestLossAt: now)
        let model = LaunchSheetModel(offer: offer, existingSessions: [], alreadyRunning: [a.entryID])
        #expect(model.isAlreadyRunning(a.entryID))
        #expect(!model.canStart(a))
        #expect(model.startable.map(\.entryID) == [b.entryID])
        #expect(!model.showsStartAll, "with only one launchable item, \"Start All\" duplicates the inline button")
    }

    @Test("Coordinator: opens the project's launch sheet; shows a notice when none of the project's commands exist anymore")
    func presentsProjectLaunch() throws {
        let store = CommandBookStore()
        var projectID: UUID?, emptyID: UUID?
        store.update { doc in
            let id = doc.addManual(command: "pnpm dev", cwd: "/p", title: nil, now: now)
            projectID = doc.addProject(name: "全套", items: [ProjectItem(entryID: id, session: nil, window: nil)], now: now)
            emptyID = doc.addProject(name: "空", items: [ProjectItem(entryID: UUID(), session: nil, window: nil)],
                                   now: now)
        }
        let coordinator = CommandBookCoordinator(session: IMuxSession(), store: store, probe: NoProcessProbe(),
                                                 now: { self.now })
        coordinator.presentProjectLaunch(projectID: try #require(emptyID))
        #expect(coordinator.launchSheet == nil)
        #expect(coordinator.session.model.notice?.contains("空") == true)
        coordinator.presentProjectLaunch(projectID: try #require(projectID))
        #expect(coordinator.launchSheet?.offer.headline == "Start project “全套”")
    }
}
