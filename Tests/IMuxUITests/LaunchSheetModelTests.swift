import CommandBook
import Foundation
import Testing
@testable import IMuxUI

@Suite("state of the launch sheet")
@MainActor
struct LaunchSheetModelTests {
    private func item(_ command: String, session: String?, needsCompletion: Bool = false) -> RestartOffer.Item {
        RestartOffer.Item(entryID: UUID(), command: command, cwd: "/", session: session, window: nil,
                          needsCompletion: needsCompletion)
    }

    @Test("grouping: those returning to the original session come first, the title says whether it exists or will be created; the external-origin group goes last")
    func groups() {
        let offer = RestartOffer(items: [item("pnpm dev", session: nil), item("ssh a", session: "ccpprodna"),
                                         item("ssh b", session: "gone")],
                                 headline: "", staleNote: nil, newestLossAt: Date())
        let model = LaunchSheetModel(offer: offer, existingSessions: ["ccpprodna"])
        #expect(model.groups.map(\.title)
                == ["ccpprodna (existing session)", "gone (will be created)", "A new session for each command"])
    }

    @Test("ones needing completion cannot start; \"Start All\" appears only when two or more can start")
    func startable() {
        let a = item("pnpm dev", session: nil)
        let b = item("ngrok http 3000", session: nil)
        let secret = item("x --token ‹需补全›", session: nil, needsCompletion: true)
        let model = LaunchSheetModel(
            offer: RestartOffer(items: [a, b, secret], headline: "", staleNote: nil, newestLossAt: Date()),
            existingSessions: [])
        #expect(!model.canStart(secret))
        #expect(model.startable.map(\.entryID) == [a.entryID, b.entryID])
        #expect(model.showsStartAll)
        #expect(model.startAllTitle == "Start All (2)")
        #expect(!model.isFinished)
    }

    @Test("ignore: the row disappears, an empty group is not shown, the callback gets the entry; ends once everything is handled")
    func ignore() {
        let a = item("pnpm dev", session: nil)
        let b = item("ssh a", session: "ccpprodna")
        var forgotten: [UUID] = []
        let model = LaunchSheetModel(
            offer: RestartOffer(items: [a, b], headline: "", staleNote: nil, newestLossAt: Date()),
            existingSessions: [], onIgnore: { forgotten.append($0) })
        model.ignore(b)
        #expect(forgotten == [b.entryID])
        #expect(model.visibleGroups.map(\.id) == ["external"])
        #expect(!model.showsStartAll)
        model.ignore(a)
        #expect(model.visibleGroups.isEmpty)
        #expect(model.isFinished)
    }
}
