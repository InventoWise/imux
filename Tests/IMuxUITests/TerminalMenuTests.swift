import AppKit
import SwiftTerm
import Testing
@testable import IMuxUI

@Suite("Terminal-area context menu")
@MainActor
struct TerminalMenuTests {
    private final class Log { var run: [String] = []; var insert: [String] = []; var copied: [String] = []; var pasted = 0 }

    private func context(_ log: Log, busy: String? = nil, history: [String]? = ["git status", "ls"],
                         selection: Bool = true) -> TerminalMenu.Context {
        TerminalMenu.Context(
            cwd: "/u/p", sessionPath: "/u",
            busyCommand: busy,
            history: history.map { $0.map { SessionHistory.Entry(command: $0, date: nil) } },
            copySelection: selection ? {} : nil,
            paste: { log.pasted += 1 },
            run: { log.run.append($0) },
            insert: { log.insert.append($0) },
            copyText: { log.copied.append($0) })
    }

    @Test("Four groups: common commands (no cd), command history, copy, Finder")
    func layout() {
        let items = TerminalMenu.items(context(Log()))
        #expect(items.map(\.title) == ["ls", "ls -la (hidden files, details)", "ls -lh (readable sizes)", "",
                                       "Command History", "",
                                       "Copy", "Paste", "Copy Relative Path", "Copy Absolute Path", "",
                                       "Show in Finder"])
    }

    @Test("Common commands run on the current directory, without writing `.`")
    func runsInCwd() {
        let log = Log()
        let items = TerminalMenu.items(context(log))
        items.first { $0.title == "ls" }?.action?()
        items.first { $0.title.hasPrefix("ls -la") }?.action?()
        #expect(log.run == ["ls", "ls -la"])
    }

    @Test("Foreground is not a shell: commands are greyed out; history is copy-only, not typed into the program")
    func busyForeground() {
        let log = Log()
        let items = TerminalMenu.items(context(log, busy: "vim"))
        #expect(items.filter { $0.title.hasPrefix("ls") }.allSatisfy { !$0.enabled })
        let history = try! #require(items.first { $0.title == "Command History" }?.submenu)
        history.first?.action?()
        #expect(log.insert.isEmpty)
        #expect(log.copied == ["git status"])
    }

    @Test("History submenu: most recent first; choosing one = replace it into the command line without Enter; one greyed-out hint when there is no history")
    func historySubmenu() {
        let log = Log()
        let items = TerminalMenu.items(context(log))
        let history = try! #require(items.first { $0.title == "Command History" }?.submenu)
        #expect(history.map(\.title) == ["git status", "ls"])
        history[1].action?()
        #expect(log.insert == ["ls"])
        #expect(log.run.isEmpty)

        let empty = try! #require(TerminalMenu.items(context(Log(), history: [])).first { $0.title == "Command History" }?.submenu)
        #expect(empty.map(\.title) == ["No commands yet"])
        #expect(empty.first?.enabled == false)
    }

    @Test("The history submenu has at most 20 entries; a long command is collapsed to one line and truncated in the middle")
    func historyTrimming() {
        let many = (0..<30).map { "echo \($0)" }
        let history = TerminalMenu.items(context(Log(), history: many)).first { $0.title == "Command History" }?.submenu
        #expect(history?.count == TerminalMenu.historyLimit)
        let long = "docker compose -f infra/production/docker-compose.yml up --build api web worker scheduler"
        let title = TerminalMenu.title(long)
        #expect(title.count == TerminalMenu.historyTitleLength)
        #expect(title.hasPrefix("docker compose") && title.hasSuffix("worker scheduler") && title.contains("…"))
        #expect(TerminalMenu.title("a\nb") == "a ↵ b")
    }

    @Test("With no selection \"Copy\" is greyed out; Paste works as usual")
    func clipboard() {
        let log = Log()
        let items = TerminalMenu.items(context(log, selection: false))
        #expect(items.first { $0.title == "Copy" }?.enabled == false)
        items.first { $0.title == "Paste" }?.action?()
        #expect(log.pasted == 1)
    }

    @Test("Directory and session unavailable: only copy / paste remain")
    func unknownPane() {
        let items = TerminalMenu.items(.init(copySelection: nil, paste: {}, run: { _ in }, insert: { _ in }))
        #expect(items.map(\.title) == ["Copy", "Paste"])
    }

    @Test("Every item has an icon that exists in the system (history entries and separators excepted)")
    func icons() {
        let terminal = TerminalMenu.items(context(Log()))
        let files = FileCommands.items(path: "/u/p/a.txt", isDirectory: false, isText: true,
                                       terminalCwd: "/u", sessionPath: nil, run: { _ in })
            + FileCommands.items(path: "/u/p", isDirectory: true, isText: false,
                                 terminalCwd: "/u", sessionPath: nil, run: { _ in })
            + PathMenu.items(path: "/a", base: nil, adopt: {})
        for item in (terminal + files) where !item.isSeparator {
            let icon = try! #require(item.icon, "\(item.title) has no icon")
            #expect(NSImage(systemSymbolName: icon, accessibilityDescription: nil) != nil, "\(icon) does not exist")
        }
    }

    @Test("NSMenu: a submenu expands into submenu, separators as before")
    func nsMenu() {
        let menu = BlockMenuItem.nsMenu(TerminalMenu.items(context(Log())))
        let history = try! #require(menu.items.first { $0.title == "Command History" })
        #expect(history.submenu?.items.map(\.title) == ["git status", "ls"])
        #expect(history.image != nil)
        #expect(menu.items.filter(\.isSeparatorItem).count == 3)
    }

    @Test("Right-click on a URL: the top group is each browser (the default first and marked default) + Copy Link; clicking opens with that browser")
    func linkGroup() throws {
        let log = Log()
        var opened: [(URL, String)] = []
        var ctx = context(log)
        let url = try #require(URL(string: "http://localhost:5173/"))
        ctx.link = url
        ctx.browsers = [Browser(name: "Safari", appURL: URL(fileURLWithPath: "/nope/Safari.app"), isDefault: true),
                        Browser(name: "Google Chrome", appURL: URL(fileURLWithPath: "/nope/Chrome.app"), isDefault: false)]
        ctx.openLink = { opened.append(($0, $1.name)) }
        let items = TerminalMenu.items(ctx)
        #expect(Array(items.prefix(4)).map(\.title) == ["Open in Safari (Default)", "Open in Google Chrome", "Copy Link", ""])
        items[1].action?()
        items[2].action?()
        #expect(opened.map(\.1) == ["Google Chrome"] && opened.first?.0 == url)
        #expect(log.copied == ["http://localhost:5173/"])
        #expect(!TerminalMenu.items(context(log)).contains { $0.title == "Copy Link" }, "off a URL there is no such group")
    }

    @Test("Only http / https URLs are recognized; file:, custom schemes, and ones without a host do not count")
    func webURLs() {
        #expect(Browsers.webURL("http://localhost:5173/")?.port == 5173)
        #expect(Browsers.webURL(" https://192.168.86.41:5173/ ") != nil)
        #expect(Browsers.webURL("file:///etc/passwd") == nil)
        #expect(Browsers.webURL("vscode://open") == nil)
        #expect(Browsers.webURL("http://") == nil)
    }

    @Test("Browser list: only one entry per bundle id (preferring /Applications), the default first, the rest by name")
    func browserList() {
        let apps = ["/Users/a/Downloads/Firefox.app", "/Applications/Safari.app", "/Applications/Firefox.app",
                    "/Applications/Arc.app"].map { URL(fileURLWithPath: $0) }
        let ids = ["Firefox": "org.mozilla", "Safari": "com.apple.Safari", "Arc": "company.thebrowser"]
        let list = Browsers.list(apps: apps, defaultApp: URL(fileURLWithPath: "/Applications/Safari.app"),
                                 bundleID: { url in ids[(url.lastPathComponent as NSString).deletingPathExtension] },
                                 name: { $0.lastPathComponent })
        #expect(list.map(\.name) == ["Safari", "Arc", "Firefox"])
        #expect(list.first?.isDefault == true)
        #expect(list.last?.appURL.path == "/Applications/Firefox.app")
    }

    @Test("HTTP handlers that are not browsers are filtered out: Alternate registrations (iTerm), embedded in other apps, in cache / hidden directories")
    func browserFilter() {
        #expect(Browsers.looksLikeBrowser("/Applications/Google Chrome.app", httpRank: nil))
        #expect(Browsers.looksLikeBrowser("/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app", httpRank: "Default"))
        #expect(!Browsers.looksLikeBrowser("/Applications/iTerm.app", httpRank: "Alternate"))
        #expect(!Browsers.looksLikeBrowser("/Applications/ChatGPT Atlas.app/Contents/Support/ChatGPT Atlas.app", httpRank: nil))
        #expect(!Browsers.looksLikeBrowser("/Users/a/.cache/puppeteer/chrome/Google Chrome for Testing.app", httpRank: nil))
        #expect(!Browsers.looksLikeBrowser("/Users/a/Library/Caches/ms-playwright/x/Google Chrome for Testing.app", httpRank: nil))
    }

    @Test("Vite output: SwiftTerm recognizes the whole link on the URL (right-click / ⌘-click both rely on it); the arrow and label at the start of the line do not count")
    func detectsViteURLs() throws {
        final class D: TerminalDelegate { func send(source: Terminal, data: ArraySlice<UInt8>) {} }
        let d = D()
        var options = TerminalOptions.default
        options.cols = 60; options.rows = 4
        let t = Terminal(delegate: d, options: options)
        t.feed(text: "  ➜  Local:   http://localhost:5173/\r\n  ➜  Network: http://192.168.86.41:5173/\r\n")
        func link(_ col: Int, _ row: Int) -> URL? {
            t.link(at: .screen(Position(col: col, row: row)), mode: .explicitAndImplicit).flatMap(Browsers.webURL)
        }
        #expect(link(20, 0)?.absoluteString == "http://localhost:5173/")
        #expect(link(30, 1)?.absoluteString == "http://192.168.86.41:5173/")
        #expect(link(5, 0) == nil, "Local: the label is not a link")
        withExtendedLifetime(d) {}
    }

    @Test("Hover underline position: the link covering the cell under the mouse; wide characters count by cells; none when not on a link")
    func linkHoverSpan() {
        final class D: TerminalDelegate { func send(source: Terminal, data: ArraySlice<UInt8>) {} }
        let d = D()
        var options = TerminalOptions.default
        options.cols = 60; options.rows = 3
        let t = Terminal(delegate: d, options: options)
        t.feed(text: "  ➜  Local:   http://localhost:5173/\r\n中文 http://a.io/x http://a.io/x\r\n")
        let local = LinkHover.span(of: "http://localhost:5173/", row: 0, col: 20, in: t)
        #expect(local == LinkHover.Span(row: 0, col: 14, width: 22), "the \"  ➜  Local:   \" before it takes 14 cells")
        // Two identical links on the same line: take the one under the mouse; the two Chinese characters before it take two cells each.
        #expect(LinkHover.span(of: "http://a.io/x", row: 1, col: 22, in: t) == LinkHover.Span(row: 1, col: 19, width: 13))
        #expect(LinkHover.span(of: "http://a.io/x", row: 1, col: 6, in: t) == LinkHover.Span(row: 1, col: 5, width: 13))
        #expect(LinkHover.span(of: "http://localhost:5173/", row: 0, col: 3, in: t) == nil)
        withExtendedLifetime(d) {}
    }
}
