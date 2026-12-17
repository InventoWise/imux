import CommandBook
import Foundation
import Testing
@testable import IMuxUI

@Suite("pane process tree and icon classification")
@MainActor
struct PaneProcessesTests {
    private func p(_ pid: Int32, _ ppid: Int32, _ name: String) -> ProcessSummary {
        ProcessSummary(pid: pid, ppid: ppid, pgid: pid, uid: 501, startedAt: 1000, hasTTY: true, name: name)
    }

    /// Measured shape of the cloudflare session on the default server, 2026-10-16:
    /// `-zsh`(30402) → `bash ./acme/run-all.sh`(32868) → two `cloudflared tunnel`.
    private var cloudflare: [ProcessSummary] {
        [p(30331, 1, "tmux"), p(30402, 30331, "zsh"), p(32868, 30402, "bash"),
         p(32894, 32868, "cloudflared"), p(32900, 32868, "cloudflared"), p(40000, 1, "node")]
    }

    @Test("descendants listed by level, excluding the shell itself, and not leaking into other processes")
    func descendants() {
        #expect(PaneProcesses.descendantNames(ofShell: 30402, in: cloudflare)
                == ["bash", "cloudflared", "cloudflared"])
        #expect(PaneProcesses.descendantNames(ofShell: 99, in: cloudflare) == [])
    }

    @Test("when tmux reports bash (a script), classify by the process tree: cloudflared → tunnel")
    func scriptRunningTunnel() {
        let names = PaneProcesses.descendantNames(ofShell: 30402, in: cloudflare)
        #expect(ProcessCategory.classify(command: "bash", descendants: names) == .tunnel)
    }

    @Test("a foreground process tmux recognizes is not overwritten by the process tree; an empty tree is the same as looking at command only")
    func directWins() {
        #expect(ProcessCategory.classify(command: "ssh", descendants: ["node"]) == .remote)
        #expect(ProcessCategory.classify(command: "-zsh", descendants: []) == .idleShell)
        #expect(ProcessCategory.classify(command: "make", descendants: ["sh", "node"]) == .devServer)
        #expect(ProcessCategory.classify(command: "make", descendants: ["cc"]) == .other)
    }

    @Test("no resend when the content is unchanged (@Observable notifies even on assigning an equal value)")
    func updateSkipsEqual() {
        final class Counter: @unchecked Sendable { var value = 0 }
        let processes = PaneProcesses()
        let changes = Counter()
        func track() {
            withObservationTracking { _ = processes.namesByPane } onChange: { changes.value += 1 }
        }
        track()
        processes.update(["%1": ["bash"]])
        #expect(changes.value == 1)
        track()
        processes.update(["%1": ["bash"]])
        #expect(changes.value == 1)
    }
}
