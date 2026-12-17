import Foundation
import Testing
@testable import CommandBook

/// The 30-second age threshold is covered through applyScan by the two ObservationLedgerTests cases "under 30 seconds / at 30 seconds".
@Suite("Built-in exclusion rules and destructive command cleanup")
struct AdmissionPolicyTests {
    @Test("Programs that are never a service, REPLs without a script: excluded", arguments: [
        ["vim", "a.swift"], ["/usr/bin/less", "log"], ["man", "ls"], ["htop"], ["tmux", "attach"],
        ["python3"], ["node", "--inspect"],
        ["rm", "-rf", "/Users/x/Library/Developer/XCTestDevices/A"], ["/bin/mv", "a", "b"], ["cp", "-R", "a", "b"],
        ["dd", "if=/dev/zero"], ["sudo", "rm", "-rf", "/tmp/x"], ["sudo", "-n", "killall", "node"],
        ["env", "FOO=1", "rm", "x"], ["nohup", "vim"],
    ])
    func excluded(argv: [String]) { #expect(AdmissionPolicy.isBuiltinExcluded(argv)) }

    @Test("Services, scripts, programs the user decides on: not excluded", arguments: [
        ["python3", "server.py"], ["pnpm", "dev"], ["ssh", "ec2-user@ccp-prod-na"], ["claude"],
        ["bash", "./acme/run-all.sh"], ["sudo", "pnpm", "dev"], ["env", "PORT=3000", "node", "server.js"],
        ["rsync", "-a", "a", "b"],
    ])
    func kept(argv: [String]) { #expect(!AdmissionPolicy.isBuiltinExcluded(argv)) }

    private let t0 = Date(timeIntervalSince1970: 1_789_800_000)

    private func entry(_ command: String, origin: EntryOrigin = .external(terminal: nil),
                       editedAt: Date? = nil) -> CommandEntry {
        CommandEntry(id: UUID(), command: command, cwd: "/p", observed: ObservedKey(command: command, cwd: "/p"),
                     origin: origin, needsCompletion: false, firstSeenAt: t0, lastSeenAt: t0, runCount: 1,
                     lastRun: nil, editedAt: editedAt)
    }

    @Test("On load, purge collected destructive commands along with their hidden state and run records; pinned, edited and manually added ones are left alone")
    func dropDestructive() {
        let rm = entry("rm -rf /Users/x/Library/Developer/XCTestDevices/A")
        let sudoMv = entry("sudo mv a b")
        let pinnedRm = entry("rm -rf build")
        let editedRm = entry("rm -rf dist", editedAt: t0)
        let manualRm = entry("rm -rf cache", origin: .manual)
        let dev = entry("pnpm dev")
        var doc = CommandBookDocument(entries: [rm, sudoMv, pinnedRm, editedRm, manualRm, dev],
                                      pinned: [pinnedRm.id], hidden: [rm.id, dev.id])
        doc.running.runs = [RunRecord(entryID: rm.id, run: RunIdentity(pid: 1, startedAtSeconds: 1),
                                      shell: RunIdentity(pid: 2, startedAtSeconds: 1), origin: .external(terminal: nil))]
        doc.dropDestructiveEntries()
        #expect(doc.entries.map(\.id) == [pinnedRm.id, editedRm.id, manualRm.id, dev.id])
        #expect(doc.hidden == [dev.id])
        #expect(doc.running.runs.isEmpty)
        #expect(doc.pinned == [pinnedRm.id])
    }

    @Test("Command line takes the first pipeline member, quotes stripped")
    func firstMember() {
        #expect(CommandBookDocument.firstMember(of: "'/bin/rm' -rf x | tee log") == ["/bin/rm", "-rf", "x"])
    }
}
