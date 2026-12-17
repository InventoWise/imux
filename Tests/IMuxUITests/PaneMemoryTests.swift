import CommandBook
import Darwin
import Foundation
import Testing
@testable import IMuxUI

/// spec 2026-10-16-imux-memory-design.md §3.1–3.3: footprint readings, aggregation by pane / session, display format.
@Suite("memory: footprint, aggregation by session, line count")
struct PaneMemoryTests {
    private func process(_ pid: Int32, parent: Int32, _ name: String) -> ProcessSummary {
        ProcessSummary(pid: pid, ppid: parent, pgid: pid, uid: 501, startedAt: 0, hasTTY: true, name: name)
    }

    @Test("libproc reads this process's footprint, the same order of magnitude as task_info's phys_footprint")
    func footprintOfSelf() throws {
        let viaRusage = try #require(LibprocProcessProbe().footprint(pid: getpid()))
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        #expect(status == KERN_SUCCESS)
        let viaTask = info.phys_footprint
        #expect(viaRusage > 0 && viaTask > 0)
        // The process is still allocating between the two reads, so no equality is required, only the same basis (RSS would be off by a factor of two).
        #expect(Double(viaRusage) / Double(viaTask) > 0.5 && Double(viaRusage) / Double(viaTask) < 2)
    }

    @Test("a pane's usage = shell plus all descendants; unreadable ones count as 0; only the largest few are kept")
    func paneTotals() {
        let summaries = [process(10, parent: 1, "zsh"), process(11, parent: 10, "node"),
                         process(12, parent: 11, "node"), process(13, parent: 10, "gone"),
                         process(99, parent: 1, "other")]
        let sizes: [Int32: UInt64] = [10: 1 << 20, 11: 127 << 20, 12: 16 << 20, 99: 500 << 20]
        let memory = PaneMemory.of(shell: 10, in: summaries) { sizes[$0] }
        #expect(memory.total == 144 << 20, "excludes process 99 of other panes")
        #expect(memory.top.map(\.name) == ["node", "node", "zsh"], "the unreadable gone does not enter the details")
    }

    @Test("session total: sum of the panes, details take the 3 largest in the whole session; threshold 100 MB")
    func sessionTotals() throws {
        let a = PaneMemory(total: 130 << 20, top: [.init(name: "node", bytes: 127 << 20), .init(name: "zsh", bytes: 3 << 20)])
        let b = PaneMemory(total: 30 << 20, top: [.init(name: "next-server", bytes: 29 << 20)])
        let memory = try #require(SessionMemory.of(panes: [a, b]))
        #expect(memory.total == 160 << 20)
        #expect(memory.top.map(\.name) == ["node", "next-server", "zsh"])
        #expect(memory.showsBadge)
        #expect(memory.detail == "Memory 160MB: node 127MB · next-server 29MB · zsh 3MB")
        #expect(SessionMemory.of(panes: []) == nil, "not shown without data")
        #expect(SessionMemory.of(panes: [b])?.showsBadge == false)
    }

    @Test("levels: warning from 100 MB, severe from 1 GB; the sidebar badge appears only at warning and above")
    func levels() {
        func level(_ mb: UInt64) -> SessionMemory.Level { SessionMemory(total: mb << 20, top: []).level }
        #expect(level(99) == .normal)
        #expect(level(100) == .warning)
        #expect(level(1023) == .warning)
        #expect(level(1024) == .critical)
        #expect(!SessionMemory(total: 99 << 20, top: []).showsBadge)
    }

    @Test("number format: MB rounded to integers, one decimal from 1 GB, no space between number and unit")
    func format() {
        #expect(SessionMemory.format(158 << 20) == "158MB")
        #expect(SessionMemory.format(1023 << 20) == "1023MB")
        #expect(SessionMemory.format(1229 << 20) == "1.2GB")
    }

    @Test("line count: parsing the output of display -p; thousands separators")
    func lineCount() {
        #expect(PaneLineCount.parse(["1846"]) == 1846)
        #expect(PaneLineCount.parse(["", "x"]) == nil)
        #expect(PaneLineCount.parse(["-3"]) == nil)
        #expect(PaneLineCount.parse([]) == nil)
        #expect(PaneLineCount.format(1846) == "1,846 lines")
        #expect(PaneLineCount.format(999) == "999 lines")
        #expect(PaneLineCount.format(1_234_567) == "1,234,567 lines")
    }
}
