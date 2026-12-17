import Foundation
import Testing
@testable import PortForensics

struct ParserTests {
    private func fixture(_ name: String) throws -> String {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/\(name)",
                                                 withExtension: nil))
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test("lsof single listener: pid / ppid / command name / user / address all come out")
    func parsesSingleLsof() throws {
        let listeners = LsofOutput.parse(try fixture("lsof-single.txt"))
        let l = try #require(listeners.first)
        #expect(listeners.count == 1)
        #expect(l.pid > 0)
        #expect(l.ppid > 0)
        #expect(l.commandName == "node")
        #expect(l.addresses.contains { $0.hasSuffix(":45999") })
    }

    @Test("lsof multiple fds: merged into one by pid, addresses merged")
    func mergesMultipleFDsOfSameProcess() throws {
        let listeners = LsofOutput.parse(try fixture("lsof-multi.txt"))
        #expect(Set(listeners.map(\.pid)).count == listeners.count)
        #expect(listeners.contains { $0.addresses.count > 1 })
    }

    @Test("lsof empty output gives an empty array, not a crash")
    func emptyLsofIsEmpty() throws {
        #expect(LsofOutput.parse(try fixture("lsof-empty.txt")).isEmpty)
    }

    @Test("netstat recognizes pids that lsof can't see")
    func netstatSeesWhatLsofCannot() throws {
        let text = try fixture("netstat-full.txt")
        // // The fixture has at least one LISTEN; take any one to verify parsing can give a pid
        let ports = text.split(separator: "\n")
            .filter { $0.contains("LISTEN") }
        #expect(!ports.isEmpty)
        // // Take the first listening port netstat itself reports; parsing it back must give at least one pid
        let port = try #require(Self.firstListenPort(in: text))
        guard case .listeners(let pids) = NetstatOutput.listeners(onPort: port, in: text) else {
            Issue.record("Should parse successfully"); return
        }
        #expect(!pids.isEmpty)
        #expect(pids.allSatisfy { $0 > 0 })
    }

    @Test("When the netstat format isn't recognized it reports unparseable, no guessing a pid")
    func netstatRefusesToGuess() {
        let junk = """
        Active Internet connections (including servers)
        Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)
        tcp4       0      0  *.13000                *.*                    LISTEN
        """
        #expect(NetstatOutput.listeners(onPort: 13000, in: junk) == .unparseable("Unrecognized last column"))
    }

    @Test("When nobody listens on that netstat port, an empty list is given, not unparseable")
    func netstatEmptyIsNotUnparseable() throws {
        let r = NetstatOutput.listeners(onPort: 45998, in: try fixture("netstat-full.txt"))
        #expect(r == .listeners([]))
    }

    @Test("ps tree: a command line containing spaces isn't truncated")
    func parsesProcessTreeWithSpacesInCommand() throws {
        let tree = ProcessTree.parse(try fixture("ps-tree.txt"))
        #expect(tree.count > 10)
        #expect(tree.values.contains { $0.command.contains(" ") })
        #expect(tree.values.allSatisfy { $0.pid > 0 })
    }

    @Test("The parent chain walks from the child to the root, and doesn't exceed the depth limit")
    func walksAncestry() {
        let tree: [Int32: ProcessFacts] = [
            9369: .init(pid: 9369, ppid: 56962, user: "tester", command: "node index.js"),
            56962: .init(pid: 56962, ppid: 56914, user: "tester", command: "tsx watch"),
            56914: .init(pid: 56914, ppid: 38802, user: "tester", command: "pnpm dev"),
            38802: .init(pid: 38802, ppid: 38801, user: "tester", command: "-zsh"),
            38801: .init(pid: 38801, ppid: 1, user: "tester", command: "tmux"),
        ]
        let chain = ProcessTree.chain(from: 9369, in: tree)
        #expect(chain.map(\.pid) == [9369, 56962, 56914, 38802, 38801])
    }

    @Test("When pids form a cycle the depth limit stops it, no infinite loop")
    func ancestryStopsOnCycle() {
        let tree: [Int32: ProcessFacts] = [
            10: .init(pid: 10, ppid: 11, user: "u", command: "a"),
            11: .init(pid: 11, ppid: 10, user: "u", command: "b"),
        ]
        #expect(ProcessTree.chain(from: 10, in: tree, maxDepth: 4).count == 4)
    }

    @Test("Recognizes the tmux server process")
    func recognisesTmuxServer() {
        #expect(ProcessTree.isTmuxServer(.init(pid: 1, ppid: 1, user: "u", command: "tmux")))
        #expect(ProcessTree.isTmuxServer(.init(pid: 1, ppid: 1, user: "u",
                                               command: "/opt/homebrew/bin/tmux -CC")))
        #expect(!ProcessTree.isTmuxServer(.init(pid: 1, ppid: 1, user: "u", command: "node tmuxy.js")))
    }

    @Test("Recognizes Docker's forwarding process")
    func recognisesDockerProxy() {
        #expect(DockerOutput.isDockerProxy("com.docker.backend"))
        #expect(DockerOutput.isDockerProxy("docker-proxy"))
        #expect(DockerOutput.isDockerProxy("vpnkit"))
        #expect(!DockerOutput.isDockerProxy("node"))
    }

    @Test("docker ps empty output gives an empty array")
    func emptyDockerPsIsEmpty() throws {
        #expect(DockerOutput.parse(try fixture("docker-ps-empty.txt")).isEmpty)
    }

    // // Added (not in the original brief): Docker is confirmed on this machine and the real-machine capture docker-ps.txt exists
    // // (Task 0 fixture, nginx:alpine publishing port 45997); the fallback paragraph at the end of the brief
    // // explicitly asks for "on a machine with Docker, add one more assertion against docker-ps.txt".
    @Test("docker ps real-machine output: decodes the nginx:alpine container and the 45997 port it publishes")
    func parsesRealDockerPsOutput() throws {
        let containers = DockerOutput.parse(try fixture("docker-ps.txt"))
        let c = try #require(containers.first)
        #expect(containers.count == 1)
        #expect(c.id == "b2bc43ba8f7e")
        #expect(c.name == "mux-fixture-probe")
        #expect(c.image == "nginx:alpine")
        #expect(c.ports.contains("45997"))
    }

    // // The junk of `netstatRefusesToGuess` has only 6 columns and is stopped by the length guard
    // // (cols.count >= tailColumns + 2), so the hex-validation branch was never executed.
    // // This case goes straight to it: 19 columns (the real column count of real-machine netstat -anv -p tcp), a LISTEN line
    // // for this port, process:pid also where it should be, **only the last of the trailing 8 columns is not hex**
    // // (simulating fltrs printing symbolic names). The offset arithmetic can still compute a normal-looking pid 57117
    // // — wrong yet looking right is exactly the kind that should be refused.
    @Test("netstat has enough columns but the trailing column isn't hex: better unparseable than reporting that computed pid")
    func netstatRefusesWhenTailIsNotHex() {
        let drifted = """
        Active Internet connections (including servers)
        tcp4       0      0  *.13000                *.*                    LISTEN                 0            0  131072  131072             node:57117  00100 00000106 000000000269b879 00000001 00000800      1      0 nofltr
        """
        #expect(NetstatOutput.listeners(onPort: 13000, in: drifted) == .unparseable("Unrecognized last column"))

        // // Control group: change only that one column back to valid hex in the same line, and the pid must come out.
        // // Without this half, the test could be green "by coincidence" because of the length guard or the colon guard, proving nothing about which one is acting.
        let intact = drifted.replacingOccurrences(of: " nofltr", with: " 000000")
        #expect(NetstatOutput.listeners(onPort: 13000, in: intact) == .listeners([57117]))
    }

    // // `parsesProcessTreeWithSpacesInCommand` can't catch a missing trim — the leading spaces themselves satisfy
    // // `contains(" ")`. This case specifically locks that command shouldn't carry the user column's fixed-width padding spaces in front.
    @Test("ps tree: the user column's fixed-width padding spaces don't stick into command")
    func processTreeCommandHasNoLeadingPadding() throws {
        let tree = ProcessTree.parse(try fixture("ps-tree.txt"))
        #expect(tree.values.allSatisfy { !$0.command.hasPrefix(" ") })
        let launchd = try #require(tree[1])
        #expect(launchd.command == "/sbin/launchd")
    }

    private static func firstListenPort(in text: String) -> Int? {
        for line in text.split(separator: "\n") where line.contains("LISTEN") {
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            guard cols.count > 3, let dot = cols[3].lastIndex(of: ".") else { continue }
            if let p = Int(cols[3][cols[3].index(after: dot)...]) { return p }
        }
        return nil
    }
}
