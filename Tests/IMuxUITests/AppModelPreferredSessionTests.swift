import Foundation
import Testing
@testable import IMuxUI
@testable import TmuxCore

@Suite("AppModel: session preferred at launch (preferredSessionName)")
@MainActor
struct AppModelPreferredSessionTests {
    private func snapshot(_ sessions: [(String, String)]) -> TmuxSnapshot {
        TmuxSnapshot(
            sessions: sessions.map {
                TmuxSessionInfo(sessionID: $0.0, name: $0.1, attachedClients: 0, activity: 0)
            },
            windows: sessions.map {
                TmuxWindowInfo(sessionID: $0.0, windowID: "@\($0.0.dropFirst())", index: 0,
                               name: "w", isActive: true, layout: "")
            },
            panes: [])
    }

    @Test("match by name: first selection picks the preferredSessionName session, not the first one")
    func hitsByName() {
        let model = AppModel()
        model.preferredSessionName = "web"
        model.apply(snapshot([("$1", "api"), ("$2", "web")]))
        #expect(model.selectedSessionID == "$2")
    }

    @Test("used once: after the selected session disappears, fall back to sessions.first")
    func usedOnlyOnce() {
        let model = AppModel()
        model.preferredSessionName = "web"
        model.apply(snapshot([("$1", "api"), ("$2", "web")]))
        #expect(model.preferredSessionName == nil)
        model.apply(snapshot([("$1", "api"), ("$3", "web")]))   // old $2 is gone, a same-named one is created
        #expect(model.selectedSessionID == "$1")
    }

    @Test("name does not exist: fall back to sessions.first")
    func missingNameFallsBack() {
        let model = AppModel()
        model.preferredSessionName = "nope"
        model.apply(snapshot([("$2", "web"), ("$1", "api")]))
        #expect(model.selectedSessionID == "$1")
    }

    @Test("reset clears preferredSessionName")
    func resetClearsPreference() {
        let model = AppModel()
        model.preferredSessionName = "web"
        model.reset()
        #expect(model.preferredSessionName == nil)
    }
}
