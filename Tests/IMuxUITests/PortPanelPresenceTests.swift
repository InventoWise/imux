import AppKit
import Foundation
import PortForensics
import Testing
@testable import IMuxUI

/// The testable boundary of `PortPanelPresence`.
///
/// This file replaces `PortInspectorWindowControllerTests` — after the port panel moved from a standalone `NSWindow`
/// into the right sidebar of the main window, `PortInspectorWindowController` is gone entirely. **The two tests that
/// went with it, the reasons must be written down, not quietly dropped:**
///
/// - "the panel window refuses to become the main window" — it pinned `PortInspectorPanelWindow
///   .canBecomeMain == false`, guarding against "the panel stealing the main window identity, so the default `NSApp.mainWindow` of `IMuxSession.jump`
///   points at a tree with no terminal view". The panel is now in the same tree as the terminal view,
///   and this contention **structurally no longer exists**, it is not "untested".
/// - "targetFrame hugs the main window's right side" — the panel no longer has a frame of its own to place.
///
/// **A piece that is still untestable and must be named**: real occlusion events are driven by WindowServer,
/// `NSWindow.occlusionState` is read-only, and "occluded" cannot be produced in the test process. So
/// whether the observer `attach(to:)` installs really stops polling on occlusion is only checked by manual acceptance.
/// The criterion itself (`shouldPoll`) was extracted into a pure function and pinned; the wiring half was not.
@MainActor
struct PortPanelPresenceTests {
    /// It does not need to actually return anything — the tests that use it never reach `run()`.
    struct InertRunner: ProcessRunner {
        func run(_ executable: String, _ arguments: [String],
                 timeout: Duration) async -> RunResult {
            RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
        }
    }
    struct InertTerminator: ProcessTerminator {
        func terminate(pid: Int32, signal: Int32) -> Bool { true }
    }

    private func model() -> PortForensicsModel {
        PortForensicsModel(inspector: PortInspector(runner: InertRunner()),
                           terminator: InertTerminator(),
                           panes: { [:] }, sessionNames: { [:] })
    }

    // MARK: - Wiring and teardown

    @Test("teardown is idempotent — calling it twice in a row does not crash")
    func teardownIsIdempotent() {
        let m = model()
        let presence = PortPanelPresence(model: m)
        presence.teardown()
        presence.teardown()
        #expect(m.onPanelOpenChanged == nil)
    }

    @Test("attach(nil) is safe — it is the state before the view has entered a window")
    func attachNilIsSafe() {
        let m = model()
        let presence = PortPanelPresence(model: m)
        presence.attach(to: nil)
        presence.teardown()
        #expect(m.onPanelOpenChanged == nil)
    }

    // MARK: - Polling criterion

    @Test("poll only when \"the panel is open\" and \"the host is visible\"")
    func shouldPollNeedsBoth() {
        #expect(PortPanelPresence.shouldPoll(panelOpen: true, hostVisible: true))
        #expect(!PortPanelPresence.shouldPoll(panelOpen: true, hostVisible: false))
        #expect(!PortPanelPresence.shouldPoll(panelOpen: false, hostVisible: true))
        #expect(!PortPanelPresence.shouldPoll(panelOpen: false, hostVisible: false))
    }

    // MARK: - Polling really can be stopped

    /// Counts how many times lsof is called, used to assert "polling really stopped", not by guessing time.
    final class CountingRunner: ProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var lsofCount = 0
        func count() -> Int { lock.withLock { lsofCount } }
        func run(_ executable: String, _ arguments: [String],
                 timeout: Duration) async -> RunResult {
            try? await Task.sleep(for: .milliseconds(2))
            let key = ([executable] + arguments).joined(separator: " ")
            if key.contains("lsof") {
                lock.withLock { lsofCount += 1 }
                return RunResult(stdout: "p12345\nR1\ncnode\nL\(NSUserName())\nn*:13000\n",
                                 stderr: "", exitCode: 0, timedOut: false)
            }
            return RunResult(stdout: "", stderr: "", exitCode: 1, timedOut: false)
        }
    }

    private func waitUntil(_ bound: Duration = .seconds(3),
                           _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: bound)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    /// **How it is triggered: call `m.onPanelOpenChanged?(false)` directly, not `model.closePanel()`
    /// — this was a correction forced by mutation testing, and must be carried over together when moving**. `closePanel()`'s own
    /// implementation is `setPollingEnabled(false); setPanelOpen(false)`, and **before** triggering the callback
    /// it has already stopped polling independently once. Triggering with it, deleting the line
    /// `setPollingEnabled` in presence entirely leaves this test **still green** — a false positive that claims to be effective but
    /// cannot detect the regression. Calling the callback directly bypasses that redundant call.
    ///
    /// **Cost**: this path does not go through `setPanelOpen`, and `model.isPanelOpen` does not flip to
    /// `false`; this test's target is only "the step of closing the panel stops polling", and state consistency is
    /// covered by `PortWindowTests`, not repeated.
    @Test("polling really stops on receiving \"panel closed\"")
    func closingStopsPolling() async {
        let runner = CountingRunner()
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: InertTerminator(),
                                   panes: { [:] }, sessionNames: { [:] },
                                   pollInterval: .milliseconds(20))
        m.openPanel(port: 13000)   // presence does not exist yet, so it triggers no side effects.
        #expect(await waitUntil { m.report != nil }, "precondition does not hold")

        let presence = PortPanelPresence(model: m)
        m.setPollingEnabled(true)
        #expect(await waitUntil { runner.count() >= 2 },
                "polling did not start first, so the later 'stopped' assertion is meaningless")

        m.onPanelOpenChanged?(false)
        try? await Task.sleep(for: .milliseconds(60))
        let settled = runner.count()
        try? await Task.sleep(for: .milliseconds(120))
        #expect(runner.count() == settled, "closing the panel did not really stop polling")

        presence.teardown()
    }

    /// Merely setting `onPanelOpenChanged` to nil does not retroactively cancel a polling Task that is already running.
    /// `ContentView.onDisappear` firing while the panel is still open (the whole main window is closed) is a real path,
    /// and `teardown()` must stop the polling explicitly, otherwise that Task is orphaned and spins: one round of lsof + ps every 4 seconds,
    /// with no UI watching and no code path able to call it off any more.
    @Test("teardown() also stops polling when the panel is still open and polling is still running")
    func teardownStopsPollingEvenWhilePanelStillOpen() async {
        let runner = CountingRunner()
        let m = PortForensicsModel(inspector: PortInspector(runner: runner),
                                   terminator: InertTerminator(),
                                   panes: { [:] }, sessionNames: { [:] },
                                   pollInterval: .milliseconds(20))
        m.openPanel(port: 13000)
        #expect(await waitUntil { m.report != nil }, "precondition does not hold")

        let presence = PortPanelPresence(model: m)
        m.setPollingEnabled(true)
        #expect(await waitUntil { runner.count() >= 2 }, "polling did not start first")

        presence.teardown()
        try? await Task.sleep(for: .milliseconds(60))
        let settled = runner.count()
        try? await Task.sleep(for: .milliseconds(120))
        #expect(runner.count() == settled, "polling should already have stopped after teardown(), it must not be orphaned and spin")
    }
}
