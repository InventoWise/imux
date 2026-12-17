import Foundation
import Testing
@testable import IMuxUI
@testable import TmuxCore

@Suite("Sidebar groups: by session_path")
@MainActor
struct SessionSectionTests {
    let home = "/Users/x"

    private func s(_ id: String, _ name: String, _ path: String) -> TmuxSessionInfo {
        TmuxSessionInfo(sessionID: id, name: name, attachedClients: 0, activity: 0, path: path)
    }

    @Test("Same directory forms one group; home first, others by directory name; within a group by name; an empty path counts as home")
    func groupsAndOrders() {
        let sections = SessionSection.group([
            s("$1", "web", "/Users/x/p/app-web"),
            s("$2", "api", "/Users/x/p/app-api"),
            s("$3", "8", home),
            s("$4", "10", "/Users/x/p/app-api"),
            s("$5", "old", ""),
            s("$6", "EZ", "/Users/x/v/ez-pos"),
        ], home: home)
        #expect(sections.map(\.title) == ["~", "app-api", "app-web", "ez-pos"])
        #expect(sections[1].sessions.map(\.name) == ["10", "api"])
        #expect(sections[0].sessions.map(\.name) == ["8", "old"])
    }

    /// The home group name follows zsh's default prompt `%n@%m %~`: the host name takes only the first segment (`%m`); if unavailable only the user name is written.
    @Test("The home group name is user@host ~")
    func homeTitleLooksLikePrompt() {
        #expect(SessionSection.homeTitle(user: "tester", host: "mac.lan") == "tester@mac ~")
        #expect(SessionSection.homeTitle(user: "tester", host: "mac") == "tester@mac ~")
        #expect(SessionSection.homeTitle(user: "tester", host: "") == "tester ~")
        let sections = SessionSection.group([s("$1", "a", home)], home: home, homeTitle: "tester@mac ~")
        #expect(sections.map(\.title) == ["tester@mac ~"])
    }

    @Test("Same name in different directories: include the parent directory")
    func disambiguatesSameBasename() {
        let sections = SessionSection.group([
            s("$1", "a", "/Users/x/one/app"),
            s("$2", "b", "/Users/x/two/app"),
        ], home: home)
        #expect(Set(sections.map(\.title)) == ["one/app", "two/app"])
    }

    @Test("AppModel.sessions is the flattened group order: ⌘1–9 / ⌃Tab match the screen")
    func sidebarPositionFollowsSections() {
        let model = AppModel(home: home, homeTitle: "~")
        model.apply(TmuxSnapshot(sessions: [
            s("$1", "a", home),
            s("$2", "z", "/Users/x/p/alpha"),
        ], windows: [], panes: []))
        #expect(model.sections.map(\.title) == ["~", "alpha"])
        #expect(model.sessionID(atSidebarPosition: 1) == "$1", "the home group is first, ⌘1 is its first one")
        #expect(model.adjacentSessionID(1) == "$2")
    }

    @Test("When session_path changes (attach-session -c) the periodic refresh must see it")
    func pathIsNotVolatile() {
        let a = TmuxSnapshot(sessions: [s("$1", "a", "/p")], windows: [], panes: [])
        let b = TmuxSnapshot(sessions: [s("$1", "a", "/q")], windows: [], panes: [])
        #expect(!a.equalsIgnoringVolatile(b))
    }

    // MARK: - SessionHome: grouping does not follow cd

    @Test("Inside the start directory (itself and subdirectories); a same-name prefix and parent directories do not count")
    func homeContains() {
        #expect(SessionHome.contains("/a/api", home: "/a/api"))
        #expect(SessionHome.contains("/a/api/src", home: "/a/api/"))
        #expect(!SessionHome.contains("/a/apix", home: "/a/api"))
        #expect(!SessionHome.contains("/a", home: "/a/api"))
        #expect(SessionHome.contains("/x", home: "/"))
        #expect(SessionHome.contains("/x", home: ""), "with no start directory there is no hint")
    }

    @Test("Regroup target: exists only when the current directory differs from the start directory; a subdirectory may also be regrouped to")
    func adoptTarget() {
        #expect(SessionHome.adoptTarget(currentPath: "/a/api/", home: "/a/api") == nil)
        #expect(SessionHome.adoptTarget(currentPath: nil, home: "/a/api") == nil)
        #expect(SessionHome.adoptTarget(currentPath: "/a/web", home: "/a/api") == "/a/web")
        #expect(SessionHome.adoptTarget(currentPath: "/a/api/src", home: "/a/api") == "/a/api/src")
    }

    @Test("A symlink pointing to the same directory does not count as leaving: /tmp and /private/tmp; a same-name prefix after the symlink still does not count")
    func homeResolvesSymlinks() throws {
        #expect(SessionHome.contains("/private/tmp", home: "/tmp"))
        #expect(SessionHome.contains("/private/tmp/x", home: "/tmp/"))
        #expect(SessionHome.adoptTarget(currentPath: "/private/tmp", home: "/tmp") == nil)

        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("imux-home-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        for dir in ["api/src", "apix"] {
            try fm.createDirectory(at: base.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        let link = base.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: base.appendingPathComponent("api"))
        let real = URL(fileURLWithPath: base.path).resolvingSymlinksInPath()

        #expect(SessionHome.contains(real.appendingPathComponent("api/src").path, home: link.path))
        #expect(!SessionHome.contains(real.appendingPathComponent("apix").path, home: link.path))
        #expect(SessionHome.adoptTarget(currentPath: real.appendingPathComponent("api").path, home: link.path) == nil)
        let apix = real.appendingPathComponent("apix").path
        #expect(SessionHome.adoptTarget(currentPath: apix, home: link.path) == apix)
    }
}
