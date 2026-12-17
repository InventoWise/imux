import Testing
import Foundation
import Darwin
@testable import TmuxCore
@testable import TmuxRender

/// A short-run version of gate 4 (about 93 seconds). **Not run by default**, enable on demand:
///
///     MUX_SOAK=1 swift test --filter IntegrationSuite
///
/// Risk guarded: unbounded memory growth of the renderer (scrollback capped at 5000 lines) under sustained high output.
/// Why it isn't run by default: one test takes a minute and a half of the integration tests; measured growth is far below the 50 MB budget (2026-10-24: baseline 166 MB, peak 166 MB, growth 0); and what it measures is
/// the RSS of the **whole test process** (`mach_task_basic_info`), not iMux itself, mixed with the test framework and
/// leftovers of other suites, so its discriminating power is limited. The real long-running stress test (a release build of the iMux process,
/// RSS/CPU written to docs/soak-*.csv) goes through scripts/soak.sh.
extension IntegrationSuite {
  @Suite("Gate 4 long-run stability",
         .enabled(if: ProcessInfo.processInfo.environment["MUX_SOAK"] != nil))
  @MainActor
  struct SoakTests {
    @Test func memoryStaysFlatUnderContinuousOutput() async throws {
        let harness = try TmuxHarness()
        try harness.makeSession()
        defer { harness.kill() }

        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmuxPath, socketName: harness.socketName,
            sessionName: harness.sessionName, rows: 24, cols: 80))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let session = PaneTerminalSession(paneID: "%0", cols: 80, rows: 24)
        let pump = Task {
            for await message in client.events {
                switch message {
                case .output(let p, let bytes) where p == "%0",
                     .extendedOutput(let p, _, let bytes) where p == "%0":
                    session.feed(bytes)
                default:
                    break
                }
            }
        }
        defer { pump.cancel() }

        _ = try await client.run(TmuxInput.textCommand(
            "while true; do date; done", pane: "%0"))
        _ = try await client.run(TmuxInput.keyCommand(.enter, pane: "%0"))

        try await Task.sleep(for: .seconds(15))
        let baseline = currentResidentBytes()

        var samples: [UInt64] = []
        for _ in 0..<15 {
            try await Task.sleep(for: .seconds(5))
            samples.append(currentResidentBytes())
        }

        _ = try? await client.run(TmuxInput.keyCommand(.control("c"), pane: "%0"))

        let peak = samples.max() ?? baseline
        let final = samples.last ?? baseline
        let growthMB = Double(peak > baseline ? peak - baseline : 0) / 1_048_576
        let driftMB = Double(final > baseline ? final - baseline : 0) / 1_048_576
        print("""
        [Gate 4 short run] baseline \(baseline / 1_048_576) MB, peak \(peak / 1_048_576) MB, \
        final \(final / 1_048_576) MB
          peak growth \(String(format: "%.1f", growthMB)) MB / 90s, \
        final drift \(String(format: "%.1f", driftMB)) MB
        """)

        // // The renderer's scrollback is capped at 5000 lines; no matter how much output there is it shouldn't grow without bound.
        #expect(growthMB < 50.0, "memory grew \(growthMB) MB within 90 seconds, suspected unbounded growth")
    }

    private func currentResidentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.resident_size : 0
    }
}
}
