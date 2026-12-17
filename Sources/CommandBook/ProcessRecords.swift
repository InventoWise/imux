import Foundation

/// Lightweight per-process fields from a full table scan, all from `proc_pidinfo(PROC_PIDTBSDINFO)`.
/// No command line: command lines are only read for the few candidates (the two-stage probe of spec §4.2).
public struct ProcessSummary: Codable, Equatable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let pgid: Int32
    public let uid: UInt32
    /// Start time, Unix seconds. **pids get reused**; a run's identity is pid + start time.
    public let startedAt: Int64
    /// Whether there is a controlling terminal (`e_tdev != NODEV`).
    public let hasTTY: Bool
    /// Executable name: `pbi_name` (at most 32 bytes), falling back to `pbi_comm` (16 bytes) when empty.
    public let name: String

    public init(pid: Int32, ppid: Int32, pgid: Int32, uid: UInt32,
                startedAt: Int64, hasTTY: Bool, name: String) {
        self.pid = pid; self.ppid = ppid; self.pgid = pgid; self.uid = uid
        self.startedAt = startedAt; self.hasTTY = hasTTY; self.name = name
    }
}

/// Heavy fields of a single process. **Only PATH, not the full environment**: a process environment may contain secrets,
/// and the probe implementation takes only PATH and discards the rest on the spot (spec §4.2, §10). The privacy boundary is guaranteed by the type.
public struct ProcessDetails: Codable, Equatable, Sendable {
    public let argv: [String]
    public let path: String?
    public let cwd: String?

    public init(argv: [String], path: String?, cwd: String?) {
        self.argv = argv; self.path = path; self.cwd = cwd
    }
}

public enum ProcessProbeError: Error, Equatable {
    /// The process table can't be read. The whole scan round is void — "can't read" must not be taken as "everything stopped".
    case listFailed
}

public protocol ProcessProbe: Sendable {
    func summaries() throws -> [ProcessSummary]
    func details(pid: Int32) -> ProcessDetails?
    /// Memory footprint of the process (footprint, the figure of Activity Monitor's "Memory" column), in bytes. nil if unreadable.
    func footprint(pid: Int32) -> UInt64?
}

extension ProcessProbe {
    /// Unreadable by default: probes that only care about the process table (fake probes in tests) needn't implement it.
    public func footprint(pid: Int32) -> UInt64? { nil }
}
