import Foundation
import PortForensics
import Testing
import TmuxCore
@testable import IMuxUI

/// The full list of the port view (spec 2026-10-16-imux-port-view-design §3.3–3.5).
@MainActor
@Suite("port view: full list")
struct PortListingModelTests {
    /// Full lsof lists two listeners: 3000 (node in a pane) and 2000 (a daemon); ps gives the parent chain.
    final class ListingRunner: ProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        var failListing = false
        func log() -> [String] { lock.withLock { calls } }
        func run(_ executable: String, _ arguments: [String], timeout: Duration) async -> RunResult {
            try? await Task.sleep(for: .milliseconds(2))
            let key = ([executable] + arguments).joined(separator: " ")
            lock.withLock { calls.append(key) }
            if key.contains("lsof"), !arguments.contains(where: { $0.hasPrefix("-iTCP:") }) {
                if lock.withLock({ failListing }) { return RunResult(stdout: "", stderr: "", exitCode: 0, timedOut: true) }
                return RunResult(stdout: "p200\nR1\ncdaemon\nLroot\nn*:2000\np300\nR30\ncnode\nL\(NSUserName())\nn*:3000\nn[::1]:3000\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            if key.contains("ps -axo") {
                return RunResult(stdout: "    1     0 root /sbin/launchd\n  200     1 root daemon\n   30     1 me -zsh\n  300    30 me node server.js\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
        }
    }
    struct InertTerminator: ProcessTerminator {
        func terminate(pid: Int32, signal: Int32) -> Bool { true }
    }

    private func pane() -> TmuxPaneInfo {
        TmuxPaneInfo(sessionID: "$1", windowID: "@1", paneID: "%3", index: 0, isActive: true,
                     width: 80, height: 24, currentPath: "/tmp", currentCommand: "node", title: "",
                     cursorX: 0, cursorY: 0, alternateOn: false, wrap: true, cursorVisible: true,
                     insertMode: false, applicationCursorKeys: false, applicationKeypad: false,
                     originMode: false, scrollRegion: 0...23, savedCursorX: nil, savedCursorY: nil,
                     mouseMode: .off, mouseSGR: false, left: 0, top: 0, right: 79, bottom: 23,
                     panePID: 30)
    }

    private func model(_ runner: ListingRunner) -> PortForensicsModel {
        let pane = pane()
        return PortForensicsModel(inspector: PortInspector(runner: runner), terminator: InertTerminator(),
                                  panes: { [30: pane] }, sessionNames: { ["$1": "api"] },
                                  pollInterval: .milliseconds(20))
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test("opening the view lists all listeners: those in panes come first, dual-stack addresses merge into one row")
    func pollingFillsListing() async throws {
        let runner = ListingRunner()
        let m = model(runner)
        m.openPanel(port: nil)
        m.setPollingEnabled(true)
        #expect(await waitUntil { m.listing.lastUpdated != nil })
        m.setPollingEnabled(false)
        let rows = m.listing.rows
        #expect(rows.map(\.port) == [3000, 2000])
        guard case .pane(_, let name, _, _, let paneID) = try #require(rows.first).attribution else {
            Issue.record("3000 should belong to a pane"); return
        }
        #expect((name, paneID) == ("api", "%3"))
        #expect(rows.first?.entry.addresses == ["*:3000", "[::1]:3000"])
        #expect(rows.last?.attribution == .unattributed)
    }

    @Test("background refresh failed: keep the previous list and record the reason")
    func backgroundFailureKeepsRows() async {
        let runner = ListingRunner()
        let m = model(runner)
        m.openPanel(port: nil)
        m.setPollingEnabled(true)
        #expect(await waitUntil { m.listing.lastUpdated != nil })
        runner.failListing = true
        #expect(await waitUntil { m.listing.lastFailure != nil })
        m.setPollingEnabled(false)
        #expect(m.listing.rows.count == 2)
        #expect(m.listing.lastFailure == "lsof timed out")
    }

    @Test("expanding a row = selecting that port and looking it up; collapsing clears")
    func selectAndCollapse() async {
        let runner = ListingRunner()
        let m = model(runner)
        m.openPanel(port: 3000)
        #expect(m.selectedPort == 3000)
        m.openPanel(port: nil)
        #expect(m.selectedPort == nil)
        #expect(m.report == nil)
    }

    @Test("filter: pure digits match the port prefix, otherwise a process name substring, case-insensitive")
    func filter() {
        func row(_ port: Int, _ name: String) -> PortListingModel.Row {
            PortListingModel.Row(entry: PortListEntry(port: port,
                                                      listener: Listener(pid: Int32(port), ppid: 1, user: "me",
                                                                         commandName: name, addresses: []),
                                                      addresses: []),
                                 attribution: .unattributed, isDockerProxy: false)
        }
        let rows = [row(3000, "node"), row(3001, "Python"), row(5432, "postgres")]
        #expect(PortListingModel.filter(rows, query: "30").map(\.port) == [3000, 3001])
        #expect(PortListingModel.filter(rows, query: "py").map(\.port) == [3001])
        #expect(PortListingModel.filter(rows, query: " ").count == 3)
        #expect(PortListingModel.filter(rows, query: "999").isEmpty)
    }

    @Test("header sorting: ascending / descending by column, ties finish by port; nil keeps the default order")
    func sorting() {
        func row(_ port: Int, _ name: String, pid: Int32) -> PortListingModel.Row {
            PortListingModel.Row(entry: PortListEntry(port: port,
                                                      listener: Listener(pid: pid, ppid: 1, user: "me",
                                                                         commandName: name, addresses: ["*:\(port)"]),
                                                      addresses: ["*:\(port)"]),
                                 attribution: .unattributed, isDockerProxy: false)
        }
        let rows = [row(5000, "node", pid: 9), row(3000, "Python", pid: 30), row(4000, "node", pid: 1)]
        #expect(PortListingModel.sorted(rows, by: nil, ascending: true).map(\.port) == [5000, 3000, 4000])
        #expect(PortListingModel.sorted(rows, by: .port, ascending: true).map(\.port) == [3000, 4000, 5000])
        #expect(PortListingModel.sorted(rows, by: .port, ascending: false).map(\.port) == [5000, 4000, 3000])
        #expect(PortListingModel.sorted(rows, by: .pid, ascending: true).map(\.port) == [4000, 5000, 3000])
        #expect(PortListingModel.sorted(rows, by: .process, ascending: true).map(\.port) == [4000, 5000, 3000])
    }

    @Test("start time: a C-locale lstart that is recognized is written as \"MM-DD HH:mm · running for\", an unrecognized one is given as is")
    func processStart() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 16, hour: 3, minute: 0, second: 41)))
        #expect(ProcessStart.describe("Fri Oct  2 03:00:41 2026", now: now) == "10-02 03:00 · running for 14 days")
        #expect(ProcessStart.describe("2026年10月2日", now: now) == "2026年10月2日")
        #expect(ProcessStart.uptime(90) == "1 minute")
        #expect(ProcessStart.uptime(7_200) == "2 hours")
    }
}
