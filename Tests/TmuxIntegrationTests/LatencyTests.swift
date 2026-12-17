import Testing
import Foundation
@testable import TmuxCore

/// Gate 1: keypress → echo round-trip latency.
extension IntegrationSuite {
  @Suite("Gate 1 input latency")
  struct LatencyTests {
    @Test func keystrokeEchoLatencyWithinBudget() async throws {
        let harness = try TmuxHarness()
        try harness.makeSession()
        defer { harness.kill() }

        // // Use cat as the echo source: it spits received bytes straight back, ruling out interference from the shell prompt.
        try harness.cli(["send-keys", "-t", "%0", "-H"] + TmuxEscaping.hexBytes("cat"))
        try harness.cli(["send-keys", "-t", "%0", "Enter"])
        try await Task.sleep(for: .milliseconds(600))

        let client = TmuxControlClient(config: .init(
            tmuxPath: harness.tmuxPath, socketName: harness.socketName,
            sessionName: harness.sessionName, rows: 24, cols: 80))
        try await client.connect()
        defer { Task { await client.disconnect() } }

        let report = try await LatencyProbe.measure(client: client, pane: "%0", iterations: 60)

        print("""
        [Gate 1] input latency (n=\(report.samples.count))
          p50 = \(String(format: "%.2f", report.p50)) ms  (budget < 15)
          p99 = \(String(format: "%.2f", report.p99)) ms  (budget < 40)
          max = \(String(format: "%.2f", report.maximum)) ms
        """)

        #expect(report.samples.count >= 50, "too few valid samples, the measurement is not trustworthy")
        #expect(report.p50 < 15.0, "p50 over budget")
        #expect(report.p99 < 40.0, "p99 over budget")
    }
}
}
