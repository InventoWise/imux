import Foundation
import Testing
@testable import IMuxUI
@testable import TmuxCore

@Suite("AppModel navigation: sidebar position and cycling")
@MainActor
struct AppModelNavigationTests {
    private func snapshot(sessions: [(String, String)],
                          windows: [(String, String, Int, Bool)]) -> TmuxSnapshot {
        TmuxSnapshot(
            sessions: sessions.map {
                TmuxSessionInfo(sessionID: $0.0, name: $0.1, attachedClients: 0, activity: 0)
            },
            windows: windows.map {
                TmuxWindowInfo(sessionID: $0.0, windowID: $0.1, index: $0.2,
                               name: "w\($0.2)", isActive: $0.3, layout: "")
            },
            panes: [],
            sequence: 0)
    }

    @Test("nth sidebar session: sidebar order (sorted by name), out of range is nil")
    func sessionAtSidebarPosition() {
        let model = AppModel()
        model.apply(snapshot(sessions: [("$2", "web"), ("$1", "api")],
                             windows: [("$1", "@1", 0, true), ("$2", "@2", 0, true)]))
        #expect(model.sessionID(atSidebarPosition: 1) == "$1")
        #expect(model.sessionID(atSidebarPosition: 2) == "$2")
        #expect(model.sessionID(atSidebarPosition: 3) == nil)
        #expect(model.sessionID(atSidebarPosition: 0) == nil)
    }

    @Test("⌃Tab cycles sessions, wrapping around; nil when there is only one")
    func cycleSessions() {
        let model = AppModel()
        model.apply(snapshot(sessions: [("$1", "a"), ("$2", "b"), ("$3", "c")],
                             windows: [("$1", "@1", 0, true), ("$2", "@2", 0, true),
                                       ("$3", "@3", 0, true)]))
        // apply selects the first sidebar entry (a) by default
        #expect(model.adjacentSessionID(1) == "$2")
        #expect(model.adjacentSessionID(-1) == "$3")

        let single = AppModel()
        single.apply(snapshot(sessions: [("$1", "a")], windows: [("$1", "@1", 0, true)]))
        #expect(single.adjacentSessionID(1) == nil)
    }

    @Test("⇧⌘] cycles the current session's windows by index; nil when there is only one window")
    func cycleWindows() {
        let model = AppModel()
        model.apply(snapshot(sessions: [("$1", "a")],
                             windows: [("$1", "@5", 0, false), ("$1", "@7", 1, true)]))
        // apply selects the active window @7 (index 1)
        #expect(model.adjacentWindowID(1) == "@5")
        #expect(model.adjacentWindowID(-1) == "@5")

        let single = AppModel()
        single.apply(snapshot(sessions: [("$1", "a")], windows: [("$1", "@1", 0, true)]))
        #expect(single.adjacentWindowID(1) == nil)
    }

    @Test("sidebar child rows: listed only with 2+ windows, sorted by index; not listed for a single window")
    func sidebarWindowRows() {
        let model = AppModel()
        model.apply(snapshot(sessions: [("$1", "a"), ("$2", "b")],
                             windows: [("$1", "@1", 0, true),
                                       ("$2", "@9", 2, false), ("$2", "@3", 0, true)]))
        #expect(model.sidebarWindows(of: "$1").isEmpty)
        #expect(model.sidebarWindows(of: "$2").map(\.windowID) == ["@3", "@9"])
    }
}
