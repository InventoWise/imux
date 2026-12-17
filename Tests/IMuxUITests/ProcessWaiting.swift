import CommandBook
import Foundation

enum ProcessWaitError: Error, CustomStringConvertible {
    case timedOut(String)
    var description: String {
        guard case .timedOut(let what) = self else { return "" }
        return "Timed out waiting for: \(what)"
    }
}

/// Waits for a process with a given argv to appear. Only "appears" is the wait condition; wall-clock time is just an upper bound, never compared for speed.
func waitForProcess(argv: [String], bound: Duration = .seconds(10)) async throws -> ProcessSummary {
    let probe = LibprocProcessProbe()
    let deadline = ContinuousClock.now + bound
    while ContinuousClock.now < deadline {
        if let found = try probe.summaries()
            .filter({ $0.name == argv[0] })
            .first(where: { probe.details(pid: $0.pid)?.argv == argv }) {
            return found
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    throw ProcessWaitError.timedOut(argv.joined(separator: " "))
}

func waitForProcessGone(pid: Int32, bound: Duration = .seconds(10)) async throws {
    let probe = LibprocProcessProbe()
    let deadline = ContinuousClock.now + bound
    while ContinuousClock.now < deadline {
        if try !probe.summaries().contains(where: { $0.pid == pid }) { return }
        try await Task.sleep(for: .milliseconds(100))
    }
    throw ProcessWaitError.timedOut("process \(pid) to exit")
}
