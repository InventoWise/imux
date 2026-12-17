import Foundation
import Testing
@testable import CommandBook

struct FakeProbe: ProcessProbe {
    let table: [ProcessSummary]
    let info: [Int32: ProcessDetails]
    func summaries() throws -> [ProcessSummary] { table }
    func details(pid: Int32) -> ProcessDetails? { info[pid] }
}

@Suite("fixture capture: which processes to pick and how to redact")
struct ProcessFixtureTests {
    private func summary(_ pid: Int32, _ ppid: Int32, _ name: String) -> ProcessSummary {
        ProcessSummary(pid: pid, ppid: ppid, pgid: pid, uid: 501, startedAt: 1000, hasTTY: true, name: name)
    }

    @Test("Captures the root's whole subtree and ancestor chain; details only for the subtree and the root's parent process")
    func selectsSubtreeAndAncestors() throws {
        let probe = FakeProbe(
            table: [summary(1, 0, "launchd"), summary(10, 1, "wavesrv"), summary(11, 10, "zsh"),
                    summary(12, 11, "bash"), summary(13, 12, "tail"), summary(20, 1, "unrelated")],
            info: [11: ProcessDetails(argv: ["-zsh"], path: "/bin", cwd: "/"),
                   12: ProcessDetails(argv: ["bash", "x.sh"], path: "/bin", cwd: "/"),
                   13: ProcessDetails(argv: ["tail"], path: "/bin", cwd: "/"),
                   20: ProcessDetails(argv: ["unrelated"], path: "/bin", cwd: "/")])
        let fixture = try ProcessFixture.capture(probe: probe, roots: [12], labels: [11: "outside"],
                                                 connectedPaneShellPIDs: [], uid: 501, now: 2000)
        #expect(fixture.summaries.map(\.pid) == [10, 11, 12, 13])
        #expect(Set(fixture.details.keys) == ["11", "12", "13"])
        #expect(fixture.pid(labeled: "outside") == 11)
        #expect(fixture.capturedAt == 2000)
    }

    @Test("Home directory and user name are replaced with placeholders")
    func sanitizesHomeAndUser() throws {
        let probe = FakeProbe(
            table: [summary(5, 1, "alice-tool")],
            info: [5: ProcessDetails(argv: ["run", "/Users/alice/p"], path: "/Users/alice/bin:/bin",
                                     cwd: "/Users/alice/p")])
        let fixture = try ProcessFixture.capture(probe: probe, roots: [5], labels: [:],
                                                 connectedPaneShellPIDs: [], uid: 501, now: 0)
            .sanitized(home: "/Users/alice", user: "alice")
        let details = try #require(fixture.details(for: 5))
        #expect(details.argv == ["run", "/Users/USER/p"])
        #expect(details.path == "/Users/USER/bin:/bin")
        #expect(details.cwd == "/Users/USER/p")
        #expect(fixture.summary(for: 5)?.name == "USER-tool")
    }
}

extension ProcessFixture {
    static func scenarios() throws -> ProcessFixture {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/procs-scenarios",
                                                 withExtension: "json"))
        return try JSONDecoder().decode(ProcessFixture.self, from: Data(contentsOf: url))
    }
}

extension ProcessFixtureTests {
    @Test("The fixture contains all 9 scenarios, with exactly 7 connected panes")
    func scenarioFixtureIsComplete() throws {
        let fixture = try ProcessFixture.scenarios()
        for label in ["plain", "pipeline", "subshell", "script", "zsh-c", "nested",
                      "interpreter", "other-server", "outside"] {
            #expect(fixture.pid(labeled: label) != nil, "Missing scenario \(label)")
        }
        #expect(fixture.connectedPaneShellPIDs.count == 7)
    }
}
