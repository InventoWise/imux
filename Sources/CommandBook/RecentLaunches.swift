import Foundation

/// Entries just launched by iMux that the collector hasn't recognized yet.
///
/// "Is it running" only looks at `running.runs`, and that updates only once per 10-second scan (`CommandObserver.interval`):
/// during that window a freshly launched command is neither "already running" nor absent from the restart offer, so clicking the row again,
/// closing and reopening the project launch panel, or restoring once from the restart card and once from the auto backup would each start the same command twice (mostly colliding on the port).
/// All launch entry points record into this one place, and every "already running" check counts it.
public struct RecentLaunches: Equatable, Sendable {
    /// 5 seconds more than one scan round (10 seconds), for the scan itself and scheduling delay under load.
    public static let window: TimeInterval = 15
    /// The collector records the start time in whole seconds, up to 1 second earlier than the launch moment iMux recorded.
    static let clockSlack: TimeInterval = 2

    private var launchedAt: [UUID: Date] = [:]

    public init() {}

    /// Records an entry whose launch succeeded; also drops expired ones.
    public mutating func note(_ ids: some Sequence<UUID>, at now: Date) {
        launchedAt = launchedAt.filter { now.timeIntervalSince($0.value) < Self.window }
        for id in ids { launchedAt[id] = now }
    }

    /// Still waiting for the scan to recognize: launched less than `window` ago and no run that began after this launch seen yet.
    /// Once seen it is handed to `activeEntryIDs`: if it has stopped (e.g. exited immediately) it can be launched again at once, without waiting the full 15 seconds.
    public func pending(in document: CommandBookDocument, now: Date) -> Set<UUID> {
        Set(launchedAt.compactMap { id, at in
            guard now.timeIntervalSince(at) < Self.window else { return nil }
            let seen = document.running.runs.contains {
                $0.entryID == id && $0.run.startedAt >= at.addingTimeInterval(-Self.clockSlack)
            }
            return seen ? nil : id
        })
    }
}
