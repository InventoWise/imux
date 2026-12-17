import AppKit
import PortForensics
import Testing
@testable import IMuxUI

@Suite("port list context menu")
@MainActor
struct PortRowMenuTests {
    private final class Log { var copied: [String] = []; var opened: [URL] = []; var jumped = 0; var finder: [String] = [] }

    private func items(_ log: Log, attribution: PortAttribution = .pane(sessionID: "$1", sessionName: "web", windowID: "@1",
                                                                       windowIndex: 0, paneID: "%3"),
                       docker: Bool = false, own: Bool = true, cwd: String? = "/u/web",
                       jump: Bool = true) -> [BlockMenuItem] {
        PortsView.rowMenuItems(.init(
            port: 3000, pid: 4242, isOwnProcess: own, commandLine: "node server.js", cwd: cwd,
            attribution: attribution, isDockerProxy: docker,
            copy: { log.copied.append($0) },
            openInBrowser: { log.opened.append($0) },
            jump: jump ? { log.jumped += 1 } : nil,
            showInFinder: { log.finder.append($0) }))
    }

    @Test("four groups: open, copy, stop command, Finder")
    func layout() {
        #expect(items(Log()).map(\.title) == [
            "Open in Browser", "Go to Pane", "",
            "Copy Address localhost:3000", "Copy PID", "Copy Command Line", "Copy Folder", "",
            "Copy kill 4242", "",
            "Show in Finder",
        ])
    }

    @Test("actions: browser opens http://localhost:port, go to pane, copy, Finder")
    func actions() {
        let log = Log()
        let menu = items(log)
        menu.first { $0.title == "Open in Browser" }?.action?()
        menu.first { $0.title == "Go to Pane" }?.action?()
        menu.first { $0.title == "Copy PID" }?.action?()
        menu.first { $0.title == "Show in Finder" }?.action?()
        #expect(log.opened == [URL(string: "http://localhost:3000")!])
        #expect(log.jumped == 1)
        #expect(log.copied == ["4242"])
        #expect(log.finder == ["/u/web"])
    }

    @Test("not in a pane, or cannot be jumped to: no \"Go to Pane\"; directory unknown: no directory and no Finder")
    func optionalItems() {
        let titles = items(Log(), attribution: .otherTmuxServer, cwd: nil).map(\.title)
        #expect(!titles.contains("Go to Pane"))
        #expect(!titles.contains("Copy Folder") && !titles.contains("Show in Finder"))
        #expect(!items(Log(), jump: false).map(\.title).contains("Go to Pane"))
    }

    @Test("stop command: someone else's process sudo kill; Docker forwarding gets docker stop / docker ps")
    func stopCommands() {
        #expect(items(Log(), own: false).map(\.title).contains("Copy sudo kill 4242"))
        let container = DockerContainer(id: "abc", name: "pg", image: "postgres", ports: "")
        #expect(items(Log(), attribution: .docker(container), docker: true).map(\.title).contains("Copy docker stop pg"))
        #expect(items(Log(), attribution: .unattributed, docker: true).map(\.title).contains("Copy docker ps"))
    }

    @Test("every item has an icon and it can be found in the system")
    func icons() {
        for item in items(Log()) where !item.isSeparator {
            let icon = try! #require(item.icon, "\(item.title) has no icon")
            #expect(NSImage(systemSymbolName: icon, accessibilityDescription: nil) != nil, "\(icon) does not exist")
        }
    }
}
