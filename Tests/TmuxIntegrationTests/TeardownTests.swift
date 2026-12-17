import Darwin
import Foundation
import Testing
@testable import TmuxCore

/// Cleanup paths. During the Phase 0 reflection it was measured that every connection leaked 1 fd —
/// handleExit handled %exit without terminating the transport. This group of tests pins the fix.
extension IntegrationSuite {
    @Suite("Connection cleanup")
    struct TeardownTests {
        private func openFDCount() -> Int {
            (0..<512).filter { fcntl($0, F_GETFD) != -1 }.count
        }

        @Test("No descriptor leaks after the server is killed externally")
        func serverKilledLeavesNoLeakedDescriptors() async throws {
            let baseline = openFDCount()
            for _ in 0..<6 {
                let harness = try TmuxHarness()
                try harness.makeSession()
                let client = TmuxControlClient(config: .init(
                    tmuxPath: harness.tmuxPath, socketName: harness.socketName,
                    sessionName: harness.sessionName, rows: 24, cols: 80))
                try await client.connect()
                // // Kill the server externally, and **deliberately don't call disconnect()** —
                // // this is exactly the %exit self-cleanup path.
                _ = try? harness.cli(["kill-server"])
                try await Task.sleep(for: .milliseconds(500))
                harness.kill()
            }
            try await Task.sleep(for: .seconds(1))
            let after = openFDCount()
            print("[teardown] fd: baseline \(baseline) → \(after) (after 6 connections)")
            #expect(after - baseline <= 1, "6 connections leaked \(after - baseline) fd(s)")
        }

        @Test("After the server dies, sending a command fails fast instead of hanging")
        func commandAfterServerDeathFailsFast() async throws {
            let harness = try TmuxHarness()
            try harness.makeSession()
            defer { harness.kill() }
            let client = TmuxControlClient(config: .init(
                tmuxPath: harness.tmuxPath, socketName: harness.socketName,
                sessionName: harness.sessionName, rows: 24, cols: 80))
            try await client.connect()
            _ = try? harness.cli(["kill-server"])
            try await Task.sleep(for: .milliseconds(500))

            let probe = Task { () -> Bool in
                do { _ = try await client.run("display-message -p x"); return false }
                catch { return true }
            }
            let threw = await withTaskGroup(of: Bool.self) { group in
                group.addTask { await probe.value }
                group.addTask { try? await Task.sleep(for: .seconds(3)); return false }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            #expect(threw, "after the server dies a command should throw quickly, not hang for 3 seconds")
        }

        @Test("Repeated disconnect is idempotent")
        func repeatedDisconnectIsIdempotent() async throws {
            let harness = try TmuxHarness()
            try harness.makeSession()
            defer { harness.kill() }
            let client = TmuxControlClient(config: .init(
                tmuxPath: harness.tmuxPath, socketName: harness.socketName,
                sessionName: harness.sessionName, rows: 24, cols: 80))
            try await client.connect()
            await client.disconnect()
            await client.disconnect()
            await client.disconnect()
            // // The session is still there after disconnect — the core promise of §34 isn't broken by repeated cleanup
            let listed = try harness.cli(["list-sessions", "-F", "#{session_name}"])
            #expect(listed.contains("spike"))
        }
    }
}
