import Testing
@testable import IMuxUI
@testable import TmuxCore

@Suite("Sidebar session search")
struct SessionSearchTests {
    /// The fixture uses **real data from the target user's machine**, not `Session 1 / Session 2`.
    /// The first several session names have almost the same prefix (`ccp…`): that is exactly why search must match paths,
    /// and fake data would make "searching by name is enough" look true.
    private func snapshot() -> TmuxSnapshot {
        func session(_ id: String, _ name: String, _ path: String) -> TmuxSessionInfo {
            TmuxSessionInfo(sessionID: id, name: name, attachedClients: 1, activity: 0, path: path)
        }
        func window(_ sid: String, _ wid: String, _ index: Int,
                    _ name: String, active: Bool) -> TmuxWindowInfo {
            TmuxWindowInfo(sessionID: sid, windowID: wid, index: index,
                           name: name, isActive: active, layout: "")
        }
        func pane(_ sid: String, _ wid: String, _ pid: String, _ path: String) -> TmuxPaneInfo {
            TmuxPaneInfo(
                sessionID: sid, windowID: wid, paneID: pid, index: 0, isActive: true,
                width: 80, height: 24, currentPath: path, currentCommand: "zsh", title: "",
                cursorX: 0, cursorY: 0, alternateOn: false, wrap: true, cursorVisible: true,
                insertMode: false, applicationCursorKeys: false, applicationKeypad: false,
                originMode: false, scrollRegion: 0...23, savedCursorX: nil, savedCursorY: nil,
                mouseMode: .off, mouseSGR: false,
                left: 0, top: 0, right: 79, bottom: 23)
        }
        let api = "/Users/tester/Projects/Acme/shop/app-api"
        let web = "/Users/tester/Projects/Acme/shop/app-web"
        let mux = "/Users/tester/Projects/imux"
        return TmuxSnapshot(
            sessions: [session("$0", "appdevapi", api),
                       session("$1", "appdevweb", web),
                       session("$2", "claude-ui", mux)],
            windows: [window("$0", "@0", 0, "node", active: true),
                      window("$0", "@1", 1, "zsh", active: false),
                      window("$1", "@2", 0, "node", active: true),
                      window("$2", "@3", 0, "claude", active: true)],
            panes: [pane("$0", "@0", "%0", api),
                    pane("$0", "@1", "%1", api),
                    pane("$1", "@2", "%2", web),
                    pane("$2", "@3", "%3", mux)])
    }

    /// What the sidebar would draw: one line per group, "group title: session(child rows…)", for comparing at a glance.
    private func visible(_ query: String, collapsed: Set<String> = [],
                         in snap: TmuxSnapshot? = nil) -> [String] {
        let snap = snap ?? snapshot()
        let sections = SessionSection.group(snap.sessions, home: "/Users/tester")
        return SessionSearch.visible(query, sections: sections, snapshot: snap, collapsed: collapsed) { sid in
            let windows = snap.windows(inSession: sid)
            return windows.count >= 2 ? windows : []
        }.map { section in
            "\(section.section.title): " + section.rows.map { row in
                row.windows.isEmpty ? row.session.name
                    : "\(row.session.name)(\(row.windows.map(\.name).joined(separator: ",")))"
            }.joined(separator: " ")
        }
    }

    /// Empty query = no filtering: all groups, all sessions, child rows by the sidebar rule (listed only with >= 2 windows).
    @Test("An empty query shows everything", arguments: ["", "   ", "\t"])
    func emptyQueryShowsEverything(query: String) {
        #expect(visible(query) == ["app-api: appdevapi(node,zsh)",
                                   "app-web: appdevweb",
                                   "imux: claude-ui"])
    }

    /// When only the window name matches, the session stays and the child rows are reduced to the matching one.
    @Test("Match by window name: keep only the matching child row")
    func matchesWindowName() {
        #expect(visible("zsh") == ["app-api: appdevapi(zsh)"])
    }

    /// When the session name matches, all child rows are shown: the user is looking for this session, not one of its windows.
    @Test("Match by session name: all child rows shown")
    func sessionNameKeepsAllWindows() {
        #expect(visible("appdevapi") == ["app-api: appdevapi(node,zsh)"])
    }

    /// The path is the **main value** of this feature: `appdevapi` and `appdevweb` differ by only two letters,
    /// while `app-api` / `app-web` are told apart at a glance.
    @Test("Match by path: other groups disappear entirely")
    func matchesPath() {
        #expect(visible("app-web") == ["app-web: appdevweb"])
    }

    @Test("Case-insensitive", arguments: ["CLAUDE", "Claude", "cLaUdE"])
    func caseInsensitive(query: String) {
        #expect(visible(query) == ["imux: claude-ui"])
    }

    /// A match hidden in a collapsed group is as good as not found: with a query, collapsing does not count; after clearing the query, collapsing is as before.
    @Test("Collapsed groups are temporarily expanded during search")
    func collapsedSectionsOpenWhileSearching() {
        let api = "/Users/tester/Projects/Acme/shop/app-api"
        #expect(visible("zsh", collapsed: [api]) == ["app-api: appdevapi(zsh)"])
        #expect(visible("", collapsed: [api]).first == "app-api: ")
    }

    @Test("No match shows no group at all")
    func noMatchYieldsNothing() {
        #expect(visible("zzzz-nothing").isEmpty)
    }

    /// No reordering: after filtering the original group order (= the ⌘1–9 order) is kept. `node` matches windows in two groups.
    @Test("Results keep the original group order")
    func keepsSidebarOrder() {
        #expect(visible("node") == ["app-api: appdevapi(node)", "app-web: appdevweb"])
    }

    /// The ↑↓ order = top to bottom on screen: a session row comes first, with its child rows right after it.
    @Test("Keyboard movement order matches the screen")
    func targetsFollowScreenOrder() {
        let snap = snapshot()
        let sections = SessionSection.group(snap.sessions, home: "/Users/tester")
        let visible = SessionSearch.visible("", sections: sections, snapshot: snap, collapsed: []) { sid in
            let windows = snap.windows(inSession: sid)
            return windows.count >= 2 ? windows : []
        }
        #expect(SessionSearch.targets(visible) == [.session("$0"), .window("@0"), .window("@1"),
                                                   .session("$1"), .session("$2")])
    }
}
