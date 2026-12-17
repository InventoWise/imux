import Foundation
import Testing
@testable import CommandBook

@Suite("Candidate selection: using really captured scenarios")
struct CandidateSelectorTests {
    let fixture: ProcessFixture
    init() throws { fixture = try ProcessFixture.scenarios() }

    private func select(connected: Bool = true) -> [Candidate] {
        CandidateSelector.select(
            summaries: fixture.summaries, details: fixture.details(for:), uid: fixture.uid,
            connectedPaneShellPIDs: connected ? Set(fixture.connectedPaneShellPIDs) : nil)
    }
    private func inPane(_ label: String, _ all: [Candidate]) throws -> [Candidate] {
        let pid = try #require(fixture.pid(labeled: label))
        return all.filter { $0.location == .pane(shellPID: pid) }
    }

    @Test("Ordinary command: one candidate, argv as is")
    func plain() throws {
        let found = try inPane("plain", select())
        #expect(found.map(\.members) == [[["tail", "-f", "/dev/null"]]])
    }

    @Test("Pipeline: the same process group merges into one, in start order")
    func pipeline() throws {
        let found = try inPane("pipeline", select())
        try #require(found.count == 1)
        #expect(found[0].members.map { $0.first } == ["tail", "cat"])
    }

    @Test("A command started in a subshell is attributed to the pane; cwd is the directory the subshell entered")
    func subshell() throws {
        let found = try inPane("subshell", select())
        try #require(found.count == 1)
        #expect(found[0].members == [["tail", "-f", "/dev/null"]])
        #expect(found[0].cwd?.hasSuffix("/tmp") == true)
    }

    @Test("The bash running a script is a candidate; the processes it spawns are not")
    func script() throws {
        let found = try inPane("script", select())
        try #require(found.count == 1)
        #expect(found[0].members[0].last == "./run-all.sh")
    }

    @Test("zsh -c itself is a candidate; commands inside it are not")
    func zshDashC() throws {
        let found = try inPane("zsh-c", select())
        try #require(found.count == 1)
        #expect(found[0].members[0].dropFirst().first == "-c")
    }

    @Test("A nested interactive shell is not itself a command; commands inside it go to the outer pane")
    func nested() throws {
        let paneShell = try #require(fixture.pid(labeled: "nested"))
        let found = try inPane("nested", select())
        #expect(found.map(\.members) == [[["tail", "-f", "/dev/null"]]])
        #expect(found.first?.shell.pid != paneShell)
    }

    @Test("Interpreter script in PATH: keeps the original argv and PATH, left for reconstruction")
    func interpreter() throws {
        let found = try inPane("interpreter", select())
        try #require(found.count == 1)
        #expect(found[0].members[0].count == 3)
        #expect(found[0].members[0].last == "serve")
        #expect(found[0].path?.contains("/bin") == true)
    }

    @Test("A command under another tmux server: discarded when connected")
    func otherServerDropped() throws {
        let other = try #require(fixture.pid(labeled: "other-server"))
        #expect(!select().contains { $0.shell.pid == other })
    }

    @Test("External terminal: a command in an expect pseudo-terminal is classified external, label unobtainable")
    func outside() throws {
        let shell = try #require(fixture.pid(labeled: "outside"))
        let found = select().filter { $0.shell.pid == shell }
        #expect(found.map(\.location) == [.external(terminal: nil)])
    }

    @Test("When not connected, everything under tmux is unattributable, external ones as usual")
    func notConnected() throws {
        let all = select(connected: false)
        #expect(all.filter { $0.location == .unattributed }.count == 8)
        #expect(all.filter { if case .external = $0.location { true } else { false } }.count == 1)
    }

    @Test("argv shape of an interactive shell", arguments: [
        (["-zsh"], true), (["zsh", "-l", "-i"], true), (["/bin/zsh"], true),
        (["zsh", "-c", "x"], false), (["bash", "x.sh"], false),
    ])
    func interactiveShellArgv(argv: [String], expected: Bool) {
        #expect(CandidateSelector.isInteractiveShellArgv(argv) == expected)
    }

    @Test("Terminal label mapping", arguments: [
        ("wavesrv.arm64", "Wave"), ("iTermServer-3.6.8", "iTerm2"), ("expect", nil),
    ] as [(String, String?)])
    func terminalLabel(name: String, expected: String?) {
        #expect(CandidateSelector.terminalLabel(forProcessName: name) == expected)
    }
}
