import Foundation
import Testing
@testable import CommandBook

@Suite("Command reconstruction and shell quoting")
struct CommandNormalizerTests {
    let nvmBin = "/Users/USER/.nvm/versions/node/v22.22.3/bin"

    @Test("The first hit in PATH is the directory containing argv[1]: reconstructed to the program name")
    func restoresPnpm() {
        let argv = ["node", "\(nvmBin)/pnpm", "dev"]
        let result = CommandNormalizer.normalize(argv, path: "\(nvmBin):/usr/bin") { $0 == "\(nvmBin)/pnpm" }
        #expect(result == ["pnpm", "dev"])
    }

    /// A group that should not be reconstructed: argv, PATH, which paths count as executable.
    struct KeepCase: Sendable, CustomTestStringConvertible {
        let argv: [String]
        let path: String?
        let isExecutable: @Sendable (String) -> Bool
        let testDescription: String
    }

    @Test("Left as is", arguments: [
        // // Directory not in PATH: reconstructing to run-all.sh would then fail to run.
        KeepCase(argv: ["bash", "/Users/USER/.cloudflared/acme/run-all.sh"], path: "/usr/bin:/bin",
                 isExecutable: { _ in false }, testDescription: "directory not in PATH"),
        // // A different directory is hit first in PATH: after reconstruction a different pnpm would run.
        KeepCase(argv: ["node", "/Users/USER/.nvm/versions/node/v22.22.3/bin/pnpm", "dev"],
                 path: "/opt/x/bin:/Users/USER/.nvm/versions/node/v22.22.3/bin",
                 isExecutable: { $0.hasSuffix("/pnpm") }, testDescription: "a different directory is hit first in PATH"),
        KeepCase(argv: ["bash", "./acme/run-all.sh"], path: "/bin",
                 isExecutable: { _ in true }, testDescription: "relative path"),
        KeepCase(argv: ["node", "/x/bin/tool"], path: nil,
                 isExecutable: { _ in true }, testDescription: "no PATH"),
    ])
    func keepsAsIs(_ keep: KeepCase) {
        #expect(CommandNormalizer.normalize(keep.argv, path: keep.path, isExecutable: keep.isExecutable) == keep.argv)
    }

    @Test("Real scenario: a node script in PATH is reconstructed to `tool serve`")
    func restoresFixtureInterpreter() throws {
        let fixture = try ProcessFixture.scenarios()
        let pane = try #require(fixture.pid(labeled: "interpreter"))
        let candidate = try #require(CandidateSelector.select(
            summaries: fixture.summaries, details: fixture.details(for:), uid: fixture.uid,
            connectedPaneShellPIDs: Set(fixture.connectedPaneShellPIDs))
            .first { $0.location == .pane(shellPID: pane) })
        // // The temp directory from capture time is already deleted: judge "executable" with the PATH in the fixture, recognizing only the tool under that bin directory.
        let directories = Set((candidate.path ?? "").split(separator: ":").map(String.init))
        let result = CommandNormalizer.normalize(candidate.members[0], path: candidate.path) {
            $0.hasSuffix("/tool") && directories.contains(($0 as NSString).deletingLastPathComponent)
        }
        #expect(result == ["tool", "serve"])
    }

    @Test("Assemble the command line: pipelines use ` | `, add single quotes when needed", arguments: [
        ([["tail", "-f", "/dev/null"], ["cat"]], "tail -f /dev/null | cat"),
        ([["bash", "-c", "echo hi"]], "bash -c 'echo hi'"),
        ([["echo", "it's"]], #"echo 'it'\''s'"#),
        ([["ngrok", "http", "--url=cheliform-rolland-indirect.ngrok-free.dev", "13000"]],
         "ngrok http --url=cheliform-rolland-indirect.ngrok-free.dev 13000"),
        ([["printf", ""]], "printf ''"),
    ])
    func commandLine(members: [[String]], expected: String) {
        #expect(CommandNormalizer.commandLine(members) == expected)
    }
}
