import Testing
import UniformTypeIdentifiers
@testable import IMuxUI

@Suite("file panel context menu commands")
struct FileCommandsTests {
    @Test("shell quoting: safe characters as is, everything else the whole string in single quotes, inner single quotes escaped")
    func quoting() {
        #expect(FileCommands.quote("src/main.swift") == "src/main.swift")
        #expect(FileCommands.quote("my file") == "'my file'")
        #expect(FileCommands.quote("it's") == "'it'\\''s'")
        #expect(FileCommands.quote("$(rm)") == "'$(rm)'")
        #expect(FileCommands.quote("=ls") == "'=ls'", "zsh expands a leading =cmd")
    }

    @Test("control characters do not enter the terminal as is: newline and Ctrl-U are written as $'\\xHH'")
    func controlCharacters() {
        #expect(FileCommands.quote("a\nb") == "$'a\\x0Ab'")
        #expect(FileCommands.quote("x\u{15}y's\\") == "$'x\\x15y\\'s\\\\'")
        #expect(!FileCommands.quote("a\u{7F}").unicodeScalars.contains { $0.value == 0x7F })
    }

    @Test("under the terminal cwd write a relative path, the cwd itself is written as ., outside write an absolute path; a leading - gets ./ padding")
    func argument() {
        #expect(FileCommands.argument("/u/p/CLAUDE.md", cwd: "/u/p") == "CLAUDE.md")
        #expect(FileCommands.argument("/u/p", cwd: "/u/p/") == ".")
        #expect(FileCommands.argument("/u/q/a", cwd: "/u/p") == "/u/q/a")
        #expect(FileCommands.argument("/u/px/a", cwd: "/u/p") == "/u/px/a")
        #expect(FileCommands.argument("/u/p/-rf", cwd: "/u/p") == "./-rf")
        #expect(FileCommands.argument("/u/p/a b", cwd: nil) == "'/u/p/a b'")
    }

    private func titles(_ dir: Bool, _ text: Bool) -> [String] {
        FileCommands.items(path: "/u/p/x", isDirectory: dir, isText: text,
                           terminalCwd: "/u/p", sessionPath: nil, run: { _ in }).map(\.title)
    }

    @Test("directory: cd / ls group, then copy path, Finder")
    func directoryMenu() {
        #expect(titles(true, false) == ["cd Here", "ls", "ls -la (hidden files, details)", "ls -lh (readable sizes)", "",
                                        "Copy Relative Path", "Copy Absolute Path", "", "Show in Finder"])
    }

    @Test("it is the terminal's own directory: no cd, ls without `.`")
    @MainActor func directoryIsTerminalCwd() {
        var sent: [String] = []
        let items = FileCommands.items(path: "/u/p", isDirectory: true, isText: false,
                                       terminalCwd: "/u/p/", sessionPath: nil) { sent.append($0) }
        #expect(items.prefix(3).map(\.title) == ["ls", "ls -la (hidden files, details)", "ls -lh (readable sizes)"])
        items.prefix(3).forEach { $0.action?() }
        #expect(sent == ["ls", "ls -la", "ls -lh"])
    }

    @Test("text file: a view group and an edit group; other files only have open")
    func fileMenus() {
        let text = titles(false, true)
        #expect(Array(text.prefix(9)) == ["cat", "less", "head -n 50", "tail -f (follow)", "",
                                          "nano", "vim", "Open with Default App", ""])
        #expect(titles(false, false).first == "Open with Default App")
    }

    @Test("the command a menu item emits carries the relative path")
    @MainActor func runsCommand() {
        var sent: [String] = []
        let items = FileCommands.items(path: "/u/p/a b.txt", isDirectory: false, isText: true,
                                       terminalCwd: "/u/p", sessionPath: nil) { sent.append($0) }
        items.first?.action?()
        #expect(sent == ["cat 'a b.txt'"])
    }

    @Test("text detection: UTType conforms to text, or there is no extension")
    @MainActor func textDetection() {
        #expect(FileBrowserModel.isText(name: "a.swift", type: .swiftSource))
        #expect(FileBrowserModel.isText(name: "Makefile", type: nil))
        #expect(FileBrowserModel.isText(name: ".gitignore", type: nil))
        #expect(!FileBrowserModel.isText(name: "a.png", type: .png))
    }

    @Test("\"current terminal directory\" of the `.` row: only the same directory (including trailing slash, ..) counts; no cwd does not count")
    func sameDirectory() {
        #expect(FileCommands.isSameDirectory("/a/b", "/a/b/"))
        #expect(FileCommands.isSameDirectory("/a/b/c/..", "/a/b"))
        #expect(!FileCommands.isSameDirectory("/a/b", "/a/bc"))
        #expect(!FileCommands.isSameDirectory("/a/b", nil))
    }
}
