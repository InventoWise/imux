import Foundation
import Testing
@testable import TmuxCore

/// The one-off child processes before connecting (finding tmux, reading the version, exit cleanup) used to "run to completion":
/// when the server is frozen `tmux list-sessions` never returns (measured with SIGSTOP on an isolated socket,
/// interrupted by alarm after 3 seconds), and when the login shell's dotfiles start a background job that holds stdout,
/// reading the pipe waits until that job exits — and these calls run on the main thread, freezing the whole UI.
@Suite("Time-bounded synchronous subprocess")
struct BoundedSubprocessTests {
    @Test("Runs to completion and returns stdout")
    func returnsOutputWhenProcessFinishes() throws {
        #expect(try BoundedSubprocess.capture("/bin/echo", ["hi"], timeout: .seconds(5)) == "hi\n")
    }

    @Test("Returns nil on timeout, and returns on time")
    func returnsNilOnTimeout() throws {
        let started = ContinuousClock.now
        #expect(try BoundedSubprocess.capture("/bin/sleep", ["5"], timeout: .milliseconds(200)) == nil)
        #expect(ContinuousClock.now - started < .seconds(3))
    }

    /// The shape of a login shell's dotfiles starting a background job: the shell itself exits right away, and a grandchild inherits stdout
    /// and never closes it. The old `readDataToEndOfFile` would wait with it to the very end.
    @Test("Not held up when a grandchild holds the pipe; output already written is still obtained")
    func grandchildHoldingPipeDoesNotBlock() throws {
        let started = ContinuousClock.now
        let output = try BoundedSubprocess.capture("/bin/sh", ["-c", "sleep 5 & echo out"],
                                                   timeout: .seconds(3))
        #expect(output == "out\n")
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test("Throws when it cannot start, not treated as a timeout")
    func throwsWhenProcessCannotLaunch() {
        #expect(throws: (any Error).self) {
            _ = try BoundedSubprocess.capture("/nonexistent/tmux", [], timeout: .seconds(1))
        }
    }
}
