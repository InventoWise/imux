import Foundation

/// Re-fetch state and publish after receiving a structural change event.
///
/// Deliberately no incremental guessing (design doc §12): event → debounce → re-list → diff → publish.
/// Simple and stable, avoids state drift.
public actor StateReconciler {
    private let client: TmuxControlClient
    private let debounce: Duration
    private var refreshTask: Task<Void, Never>?
    private var continuation: AsyncStream<TmuxSnapshot>.Continuation?
    public nonisolated let snapshots: AsyncStream<TmuxSnapshot>

    public private(set) var latest: TmuxSnapshot?
    /// The number of refreshes actually executed, used to verify the debounce took effect.
    public private(set) var refreshCount = 0

    public init(client: TmuxControlClient, debounce: Duration = .milliseconds(30)) {
        self.client = client
        self.debounce = debounce
        var cont: AsyncStream<TmuxSnapshot>.Continuation!
        self.snapshots = AsyncStream<TmuxSnapshot> { cont = $0 }
        self.continuation = cont
    }

    public func note(_ message: ControlMessage) {
        guard message.isStructural else { return }
        scheduleRefresh()
    }

    /// - Parameter ignoringVolatile: pass true for periodic refreshes: publish only when the "stable projection" changed
    ///   (see `TmuxSnapshot.equalsIgnoringVolatile`); when nothing is published `latest` does not move either,
    ///   and later structural-event refreshes still compare against the full snapshot as before.
    public func refreshNow(ignoringVolatile: Bool = false) async {
        guard let snapshot = try? await TmuxSnapshot.fetch(using: client) else { return }
        refreshCount += 1
        guard snapshot != latest else { return }
        if ignoringVolatile, let latest, snapshot.equalsIgnoringVolatile(latest) { return }
        latest = snapshot
        continuation?.yield(snapshot)
    }

    private func scheduleRefresh() {
        // An event storm is coalesced into one refresh.
        refreshTask?.cancel()
        refreshTask = Task { [debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await self.refreshNow()
        }
    }

    public func finish() {
        refreshTask?.cancel()
        continuation?.finish()
        continuation = nil
    }
}
