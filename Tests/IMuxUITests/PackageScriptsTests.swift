import Foundation
import Testing
@testable import IMuxUI

@Suite("package.json scripts")
struct PackageScriptsTests {
    private func directory(_ json: String?, lockfiles: [String] = []) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("imux-pkg-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let json { try json.write(toFile: dir + "/package.json", atomically: true, encoding: .utf8) }
        for name in lockfiles { FileManager.default.createFile(atPath: dir + "/" + name, contents: Data()) }
        return dir
    }

    @Test("listed in the order of the file, values as is")
    func keepsFileOrder() throws {
        let dir = try directory(#"""
            { "name": "x", "scripts": { "zeta": "z", "dev": "vite --port 3000",
              "build": "tsc && vite build", "alpha": "echo \"{}\"" }, "after": {"dev": 1} }
            """#)
        let package = try #require(PackageScripts.load(directory: dir))
        #expect(package.scripts.map(\.name) == ["zeta", "dev", "build", "alpha"])
        #expect(package.scripts[1].body == "vite --port 3000")
        #expect(package.scripts[3].body == #"echo "{}""#)
    }

    @Test("package manager: the packageManager field first, then the lock file, none is npm")
    func runner() throws {
        let json = #"{"scripts":{"dev":"vite"}}"#
        #expect(try PackageScripts.load(directory: directory(json, lockfiles: ["pnpm-lock.yaml"]))?.runner == .pnpm)
        #expect(try PackageScripts.load(directory: directory(json, lockfiles: ["yarn.lock"]))?.runner == .yarn)
        #expect(try PackageScripts.load(directory: directory(json, lockfiles: ["bun.lockb"]))?.runner == .bun)
        #expect(try PackageScripts.load(directory: directory(json, lockfiles: ["bun.lock"]))?.runner == .bun)
        #expect(try PackageScripts.load(directory: directory(json))?.runner == .npm)
        let pinned = #"{"packageManager":"yarn@4.1.0","scripts":{"dev":"vite"}}"#
        #expect(try PackageScripts.load(directory: directory(pinned, lockfiles: ["pnpm-lock.yaml"]))?.runner == .yarn)
    }

    @Test("command: <package manager> run <name>, the name quoted by shell rules")
    func commands() throws {
        let dir = try directory(#"{"scripts":{"test:unit":"vitest","my task":"x","it's":"y"}}"#,
                                lockfiles: ["pnpm-lock.yaml"])
        let package = try #require(PackageScripts.load(directory: dir))
        #expect(package.scripts.map(package.command) == ["pnpm run test:unit", "pnpm run 'my task'", "pnpm run 'it'\\''s'"])
    }

    @Test("no file / bad JSON / no scripts / scripts empty or not an object: nil")
    func absent() throws {
        #expect(try PackageScripts.load(directory: directory(nil)) == nil)
        #expect(try PackageScripts.load(directory: directory("{ not json")) == nil)
        #expect(try PackageScripts.load(directory: directory(#"{"name":"x"}"#)) == nil)
        #expect(try PackageScripts.load(directory: directory(#"{"scripts":{}}"#)) == nil)
        #expect(try PackageScripts.load(directory: directory(#"{"scripts":["a"]}"#)) == nil)
        #expect(try PackageScripts.load(directory: directory(#"{"scripts":{"a":1}}"#)) == nil, "values that are not strings are skipped")
    }

    @Test("menu: the submenu is titled package.json, truncated beyond the cap with a note of how many more")
    func menu() throws {
        let body = (1...35).map { "\"s\($0)\": \"echo \($0)\"" }.joined(separator: ",")
        let package = try #require(PackageScripts.load(directory: directory("{\"scripts\":{\(body)}}")))
        var ran: [String] = []
        let item = package.menuItem { ran.append($0) }
        #expect(item.title == "package.json")
        let submenu = try #require(item.submenu)
        #expect(submenu.count == PackageScripts.menuLimit + 1)
        #expect(submenu.prefix(PackageScripts.menuLimit).allSatisfy { $0.enabled })
        #expect(submenu.last?.title == "5 more…")
        submenu[0].action?()
        #expect(ran == ["npm run s1"])
    }

    @Test("pane busy: a grey line on top explains; stoppable ones are still clickable, the whole group that cannot run before exiting is greyed out")
    func busyMenu() throws {
        let package = try #require(PackageScripts.load(directory: directory(#"{"scripts":{"dev":"vite"}}"#)))
        let stoppable = try #require(package.menuItem(decision: .confirmStop("node")) { _ in }.submenu)
        #expect(stoppable.map(\.title) == ["node is running here and will be stopped first", "", "dev  —  vite"],
                "the stop item is in the parent menu, not in the submenu")
        #expect(stoppable.map(\.enabled) == [false, true, true])
        let blocked = try #require(package.menuItem(decision: .blocked("vim")) { _ in }.submenu)
        #expect(blocked.first?.title == "vim is running here. Quit it to run a script")
        #expect(blocked.filter { !$0.isSeparator }.allSatisfy { !$0.enabled })
    }

    @Test("busy classification: idle runs directly; dev server / monitor / other ask first then stop; editors, ssh, AI assistants and the like are greyed out")
    func policy() {
        #expect(ScriptRunPolicy.decide(category: .idleShell, command: "zsh") == .run)
        for category in [ProcessCategory.devServer, .monitor, .other] {
            #expect(ScriptRunPolicy.decide(category: category, command: "x") == .confirmStop("x"))
        }
        for category in [ProcessCategory.remote, .tunnel, .aiAssistant, .editor, .container, .database] {
            #expect(ScriptRunPolicy.decide(category: category, command: "x") == .blocked("x"), "\(category)")
        }
    }

    @Test("command: when the pane is already in the directory of package.json run directly, otherwise cd there first (relative path, quoted)")
    func cdPrefix() {
        #expect(ScriptRunPolicy.command("pnpm run dev", directory: "/u/p", paneCwd: "/u/p/") == "pnpm run dev")
        #expect(ScriptRunPolicy.command("pnpm run dev", directory: "/u/p/my app", paneCwd: "/u/p") == "cd 'my app' && pnpm run dev")
        #expect(ScriptRunPolicy.command("pnpm run dev", directory: "/u/q", paneCwd: "/u/p") == "cd /u/q && pnpm run dev")
        #expect(ScriptRunPolicy.command("pnpm run dev", directory: "/u/q", paneCwd: nil) == "cd /u/q && pnpm run dev")
        // The cwd tmux reports is the resolved `/private/var/…`, the file panel may give `/var/…`: still written as a relative path.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("imux-cd-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp.appendingPathComponent("app"), withIntermediateDirectories: true)
        #expect(ScriptRunPolicy.command("npm run x", directory: tmp.appendingPathComponent("app").path,
                                        paneCwd: tmp.resolvingSymlinksInPath().path.replacingOccurrences(of: "/var/", with: "/private/var/"))
                == "cd app && npm run x")
    }

    @Test("terminal area: \"Stop\" is a separate group at the top, independent of whether package.json exists")
    @MainActor
    func terminalMenuStop() {
        let stop = BlockMenuItem(title: "Stop node (Ctrl-C)") {}
        let items = TerminalMenu.items(.init(cwd: "/u/p", busyCommand: "node", stop: stop,
                                             paste: {}, run: { _ in }, insert: { _ in }))
        #expect(Array(items.prefix(3).map(\.title)) == ["Stop node (Ctrl-C)", "", "ls"])
    }

    @Test("terminal area: the package.json submenu follows the ls group")
    @MainActor
    func terminalMenu() {
        let item = BlockMenuItem(title: "package.json", submenu: [])
        let items = TerminalMenu.items(.init(cwd: "/u/p", busyCommand: nil, packageScripts: item,
                                             paste: {}, run: { _ in }, insert: { _ in }))
        #expect(Array(items.prefix(5).map(\.title)) == ["ls", "ls -la (hidden files, details)", "ls -lh (readable sizes)",
                                                        "package.json", ""])
    }
}
