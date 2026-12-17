import Foundation
import Testing
@testable import PortForensics

/// Fake runner matching on (executable, arguments containing a marker). Tests **never** run real commands.
struct FakeRunner: ProcessRunner {
    var responses: [String: RunResult]
    func run(_ executable: String, _ arguments: [String],
             timeout: Duration) async -> RunResult {
        let key = ([executable] + arguments).joined(separator: " ")
        for (needle, result) in responses where key.contains(needle) { return result }
        return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
    }
}

extension RunResult {
    static func ok(_ s: String) -> RunResult {
        RunResult(stdout: s, stderr: "", exitCode: 0, timedOut: false)
    }
    static let empty = RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
    static let timeout = RunResult(stdout: "", stderr: "", exitCode: -1, timedOut: true)
}

struct InspectorTests {
    @Test("When lsof has results, listeners are returned directly, netstat isn't run")
    func lsofWins() async {
        let runner = FakeRunner(responses: [
            "lsof": .ok("p9369\nR56962\ncnode\nLtester\nn*:13000\n"),
        ])
        let outcome = await PortInspector(runner: runner).inspect(port: 13000)
        guard case .listeners(let ls) = outcome else { Issue.record("Should be listeners"); return }
        #expect(ls.count == 1)
        #expect(ls[0].pid == 9369)
    }

    @Test("lsof empty + netstat has it → invisible (belongs to another user)")
    func fallsBackToNetstatForOtherUsers() async {
        let netstat = """
        tcp4       0      0  *.80                   *.*                    LISTEN \
        0            0  131072  131072              nginx:501    00100 00000106 \
        0000000002623996 00000001 00000800      1      0 000000
        """
        let runner = FakeRunner(responses: ["lsof": .empty, "netstat": .ok(netstat)])
        let outcome = await PortInspector(runner: runner).inspect(port: 80)
        #expect(outcome == .invisible(pids: [501]))
    }

    @Test("lsof empty + netstat empty too → free, must be able to say 'nobody is listening now'")
    func reportsFreeWhenNobodyListens() async {
        let runner = FakeRunner(responses: ["lsof": .empty, "netstat": .ok("")])
        #expect(await PortInspector(runner: runner).inspect(port: 45998) == .free)
    }

    @Test("The probe gave no answer → probeUnavailable, not free", arguments: [
        // // netstat format not recognized.
        (["lsof": .empty, "netstat": .ok("tcp4  0  0  *.80  *.*  LISTEN")], 80),
        // // lsof timed out.
        (["lsof": .timeout], 13000),
        // // lsof empty, but netstat didn't start (exitCode < 0): must not fall to free.
        (["lsof": .empty,
          "netstat": RunResult(stdout: "", stderr: "no such file", exitCode: -1, timedOut: false)], 45998),
    ] as [([String: RunResult], Int)])
    func unansweredProbeIsNotFree(responses: [String: RunResult], port: Int) async {
        let runner = FakeRunner(responses: responses)
        guard case .probeUnavailable = await PortInspector(runner: runner).inspect(port: port) else {
            Issue.record("Should be probeUnavailable, must not fall to free"); return
        }
    }

    // // M1: when both probes **failed to start** (`process.run()` throws → exitCode -1),
    // // it used to look only at `timedOut`, so it went all the way to `pids.isEmpty → .free`, and the panel said
    // // "nobody is listening on this port right now" — yet another case of turning "don't know" into "none".
    @Test("lsof never started (exitCode < 0) → probeUnavailable, not free")
    func lsofLaunchFailureIsNotFree() async {
        let runner = FakeRunner(responses: [
            "lsof": RunResult(stdout: "", stderr: "The file “lsof” doesn’t exist.",
                              exitCode: -1, timedOut: false),
        ])
        guard case .probeUnavailable(let reason) =
                await PortInspector(runner: runner).inspect(port: 13000) else {
            Issue.record("Should be probeUnavailable, must not fall to free"); return
        }
        // // stderr is the only clue in the repo that tells the user "why it didn't start", and must be carried out.
        #expect(reason.contains("lsof"))
        #expect(reason.contains("doesn’t exist"))
    }

    // // The criterion must be `< 0` rather than `!= 0`: lsof exits normally with 1 when it finds no listener,
    // // which is "asked, none". Mixing the two would make the real conclusion free impossible to state.
    @Test("lsof exit code 1 (nothing found) doesn't count as a launch failure — free must still be expressible")
    func nonZeroExitIsStillAnAnswer() async {
        let runner = FakeRunner(responses: [
            "lsof": RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false),
            "netstat": .ok(""),
        ])
        #expect(await PortInspector(runner: runner).inspect(port: 45998) == .free)
    }

    // // I1: `processTree()` used to return `[:]` on timeout too, merging "the probe didn't succeed" with "there are
    // // no processes on this machine" — so downstream `PortAttributor` deterministically reported `.unattributed`.
    @Test("ps timed out or didn't start (exitCode < 0) → processTree returns nil, not an empty dictionary", arguments: [
        RunResult.timeout,
        RunResult(stdout: "", stderr: "boom", exitCode: -1, timedOut: false),
    ])
    func processTreeFailureIsNil(ps: RunResult) async {
        let runner = FakeRunner(responses: ["ps": ps])
        #expect(await PortInspector(runner: runner).processTree() == nil)
    }

    @Test("ps ran normally → processTree gives the parsed result, not nil")
    func processTreeParsesWhenProbeSucceeds() async {
        let runner = FakeRunner(responses: ["ps": .ok("9369 1 tester node index.js\n")])
        let tree = await PortInspector(runner: runner).processTree()
        #expect(tree?[9369]?.command == "node index.js")
    }

    // // M4: the hardcoded `/usr/local/bin/docker` makes `process.run()` throw on machines like Homebrew (Apple Silicon)/colima
    // // → exitCode -1 → **always**
    // // dockerButUnreachable. That is not an edge case; it is the default behavior on those machines.
    @Test("The docker path is resolved by the candidate table, and the Homebrew location is recognized too")
    func resolvesDockerPathOutsideUsrLocal() {
        let path = DockerOutput.resolvedExecutablePath { $0 == "/opt/homebrew/bin/docker" }
        #expect(path == "/opt/homebrew/bin/docker")
    }

    @Test("When no docker candidate exists, fall back to the first candidate so the probe honestly reports 'couldn't start'")
    func fallsBackToFirstDockerCandidate() {
        #expect(DockerOutput.resolvedExecutablePath { _ in false } == "/usr/local/bin/docker")
    }

    @Test("docker couldn't be asked → dockerButUnreachable, still useful information", arguments: [
        // // The daemon isn't running (timeout).
        ["docker": RunResult.timeout],
        // // docker not in PATH: the fake runner answers exitCode 1 for unregistered commands, taking the non-zero-exit branch.
        [:],
    ] as [[String: RunResult]])
    func dockerUnreachableDegrades(responses: [String: RunResult]) async {
        let runner = FakeRunner(responses: responses)
        guard case .dockerButUnreachable = await PortInspector(runner: runner).docker(port: 13000) else {
            Issue.record("Should be dockerButUnreachable"); return
        }
    }

    @Test("docker finds a container")
    func dockerFindsContainer() async {
        let runner = FakeRunner(responses: [
            "docker": .ok("abc123\tmy-api\tnginx:alpine\t0.0.0.0:13000->80/tcp\n"),
        ])
        guard case .container(let c) = await PortInspector(runner: runner).docker(port: 13000) else {
            Issue.record("Should be container"); return
        }
        #expect(c.name == "my-api")
    }

    // // I2 fix regression: when docker gives a definite negative answer (exitCode 0 + empty output),
    // // it must be notDocker ("asked, none"), and must not be translated to dockerButUnreachable
    // // ("couldn't find out") — that would assert to the user something this code actually doesn't know.
    @Test("docker exitCode 0 + empty output = definitely none → notDocker, not dockerButUnreachable")
    func dockerConfirmsNotDocker() async {
        let runner = FakeRunner(responses: [
            "docker": RunResult(stdout: "", stderr: "", exitCode: 0, timedOut: false),
        ])
        let outcome = await PortInspector(runner: runner).docker(port: 13000)
        #expect(outcome == .notDocker)
    }
}
