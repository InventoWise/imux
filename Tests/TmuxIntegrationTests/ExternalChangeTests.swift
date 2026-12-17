import Testing
import Foundation
@testable import TmuxCore

/// When something external (iTerm2 / CLI / SSH) changes tmux, the client must follow automatically.
/// An external rename-window (design doc §53 Case 6) is guarded end to end by "external rename-window shows up in tabs" of `IMuxUITests.TabFlowTests`
/// (via StateReconciler to the model).
extension IntegrationSuite {
  @Suite("External change sync")
  struct ExternalChangeTests {
    private func awaitSnapshot(_ reconciler: StateReconciler,
                               timeout: Duration = .seconds(6),
                               where predicate: @escaping @Sendable (TmuxSnapshot) -> Bool)
        async -> TmuxSnapshot? {
        await withTaskGroup(of: TmuxSnapshot?.self) { group in
            group.addTask {
                for await snapshot in reconciler.snapshots where predicate(snapshot) {
                    return snapshot
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Regression test: when a window in another session is closed, tmux sends only `%unlinked-window-close`.
    /// An implementation that doesn't count it as a structural event would fail this test — which is exactly why it exists.
    ///
    /// The window closed must be one in **another session**: measured on tmux 3.8 (isolated socket, `-C attach`
    /// capturing events), closing a window in the attached session sends `%window-close` (closing the one being viewed
    /// also sends an extra `%session-window-changed`); only a window in a session that isn't attached sends
    /// `%unlinked-window-close`, and it is the only structural event. The older version closed the current window of this session,
    /// and removing `.unlinkedWindowClose` from `isStructural` still stayed green (mutation experiment 2026-10-24).
    @Test func externalWindowCloseRemovesIt() async throws {
        let harness = try TmuxHarness()
        try harness.makeSession()
        defer { harness.kill() }
        // // The control client is attached to the harness's session; victim is in another session and isn't its
        // // current window (`-d`), so closing it doesn't involve any other event.
        // // Turn off automatic-rename: otherwise after the shell starts tmux will send `%unlinked-window-renamed` at its leisure
        // // (a structural event), measured to land right after the kill, triggering a refresh in place of the missed %unlinked-window-close.
        try harness.cli(["set-option", "-wg", "automatic-rename", "off"])
        try harness.cli(["new-session", "-d", "-s", "other"])
        let victim = try harness.cli(["new-window", "-d", "-P", "-F", "#{window_id}", "-t", "other"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(victim.hasPrefix("@"), "got [\(victim)]")

        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmuxPath, socketName: harness.socketName,
            sessionName: harness.sessionName, rows: 24, cols: 80))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let reconciler = StateReconciler(client: client)
        let structural = Counter()
        let pump = Task {
            for await m in client.events {
                if m.isStructural { await structural.bump() }
                await reconciler.note(m)
            }
        }
        defer { pump.cancel() }

        // // First wait for the refresh triggered by the batch of events at attach (%session-changed etc.) to settle, then close the window:
        // // otherwise that refresh may land just after the kill, yielding a new snapshot without relying on %unlinked-window-close, and the mutation goes undetected.
        var primed = false
        for _ in 0..<60 {
            if let latest = await reconciler.latest, latest.windows.contains(where: { $0.windowID == victim }) {
                primed = true; break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(primed, "did not get an initial snapshot containing \(victim) within 6 seconds")
        // // Then wait for structural events to be quiet for 500ms: the attach batch may still have late arrivals.
        var quiet = false
        var seen = await structural.value
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(500))
            let now = await structural.value
            if now == seen { quiet = true; break }
            seen = now
        }
        try #require(quiet, "structural events didn't stop within 10 seconds")

        try harness.cli(["kill-window", "-t", victim])

        let after = await awaitSnapshot(reconciler) { snap in
            !snap.windows.contains { $0.windowID == victim }
        }
        #expect(after != nil, "window close not synced within 6 seconds (check whether %unlinked-window-close was missed)")
    }

    @Test func externalSplitAddsPane() async throws {
        let harness = try TmuxHarness()
        try harness.makeSession()
        defer { harness.kill() }
        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmuxPath, socketName: harness.socketName,
            sessionName: harness.sessionName, rows: 24, cols: 80))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let reconciler = StateReconciler(client: client)
        let pump = Task { for await m in client.events { await reconciler.note(m) } }
        defer { pump.cancel() }

        try harness.cli(["split-window", "-h", "-t", harness.sessionName])
        let snapshot = await awaitSnapshot(reconciler) { $0.panes.count == 2 }
        #expect(snapshot != nil, "new pane not synced within 6 seconds")
        #expect(snapshot?.windows.first?.layout.contains("{") ?? false, "the layout string of a horizontal split should contain {}")
    }

    /// Structural events should be coalesced: the number of refreshes must be **fewer than** the number of events, not one-to-one.
    ///
    /// Can't assert by "number of commands": each `cli(["new-window"])` spawns a process and waits,
    /// and the gap between adjacent commands is far larger than the debounce window, so there's no chance of coalescing across commands.
    /// The real invariant is coalescing relative to **events** — one new-window produces
    /// multiple events such as window-add / session-window-changed / layout-change.
    @Test func burstOfEventsIsDebounced() async throws {
        let harness = try TmuxHarness()
        try harness.makeSession()
        defer { harness.kill() }
        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmuxPath, socketName: harness.socketName,
            sessionName: harness.sessionName, rows: 24, cols: 80))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let reconciler = StateReconciler(client: client, debounce: .milliseconds(80))
        let structural = Counter()
        let pump = Task {
            for await m in client.events where m.isStructural {
                await structural.bump()
                await reconciler.note(m)
            }
        }
        defer { pump.cancel() }

        for _ in 0..<5 { try harness.cli(["new-window", "-a", "-t", "\(harness.sessionName):{end}"]) }
        try await Task.sleep(for: .seconds(2))

        let events = await structural.value
        let refreshes = await reconciler.refreshCount
        let latest = await reconciler.latest
        print("[T15] \(events) structural events → \(refreshes) refreshes, final window count \(latest?.windows.count ?? -1)")

        #expect(events > 5, "5 new-windows should produce more than 5 structural events, got \(events)")
        #expect(refreshes > 0, "no refresh at all")
        #expect(refreshes < events,
                "\(refreshes) refreshes / \(events) events — no coalescing happened")
        #expect(latest?.windows.count == 6, "the final state should converge to 6 windows")
    }

    private actor Counter {
        private(set) var value = 0
        func bump() { value += 1 }
    }
}
}
