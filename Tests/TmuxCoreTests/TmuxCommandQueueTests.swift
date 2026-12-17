import Foundation
import Testing
@testable import TmuxCore

@Suite("Pipelined command queue")
struct TmuxCommandQueueTests {
    /// Collects the command text that was written out, for assertions.
    ///
    /// A lock rather than an actor: `record` must complete **synchronously** inside the caller's critical section,
    /// consistent with the synchronous contract of the production writer (`PTY.writeAll`), so that the order `all()` returns
    /// is the real write order (ground truth). It used to be an `actor` + `Task { await recorder.record(text) }`,
    /// which threw the recording onto the global concurrent executor; the order in which three `Task`s reach the actor is not guaranteed,
    /// so what `all()` returned was in fact a random permutation of the write order — this once produced a flaky test,
    /// see queue-investigation.md.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var written: [String] = []

        func record(_ s: String) {
            lock.lock()
            defer { lock.unlock() }
            written.append(s)
        }

        func all() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return written
        }

        /// Wait until `count` commands have all been written out; returns whether that was reached.
        ///
        /// In `send`, "register the waiter" and "write the command" complete atomically in the same actor critical section,
        /// so "N written" is equivalent to "N waiters are queued" — the exact signal that replies can start being fed.
        /// Polling is used rather than a fixed-duration `Task.sleep`: a fixed duration may not be enough under high load,
        /// the replies would be fed to fewer waiters than expected, and the remaining waiters would never get a reply and hang forever.
        func waitForWrites(_ count: Int) async -> Bool {
            for _ in 0 ..< 1000 {
                if all().count >= count { return true }
                try? await Task.sleep(for: .milliseconds(1))
            }
            return false
        }
    }

    @Test("A single command can be resolved")
    func resolvesSingleCommand() async throws {
        let recorder = Recorder()
        let queue = TmuxCommandQueue { text in recorder.record(text) }

        async let response = queue.send("list-sessions")
        try await Task.sleep(for: .milliseconds(20))
        await queue.ingest(.begin(command: 1, timestamp: 0, flags: 1))
        await queue.ingest(.data("$0: 1 windows"))
        await queue.ingest(.end(command: 1, timestamp: 0, flags: 1))

        let result = try await response
        #expect(result.lines == ["$0: 1 windows"])
        #expect(!result.isError)
        #expect(recorder.all() == ["list-sessions\n"])
    }

    /// Three commands sent back to back, each gets its own reply — no head-of-line blocking allowed.
    ///
    /// Do not assume the order in which `async let`s reach the actor equals the source order: that is not guaranteed.
    /// An earlier version asserting in source order passed on luck for a long time, until an unrelated refactor changed the timing and exposed it.
    /// The real invariant is that **the N-th command written gets the N-th reply**, so assert in write order.
    @Test("Multiple commands are pipelined and each gets its own reply")
    func pipelinesMultipleCommandsInOrder() async throws {
        let recorder = Recorder()
        let queue = TmuxCommandQueue { text in recorder.record(text) }

        async let first = queue.send("cmd-a")
        async let second = queue.send("cmd-b")
        async let third = queue.send("cmd-c")
        #expect(await recorder.waitForWrites(3), "replies can only be fed after all three commands are written")

        // Replies arrive in write order: the 1st written gets "r1", the 2nd gets "r2"…
        for number in 1...3 {
            await queue.ingest(.begin(command: number, timestamp: 0, flags: 1))
            await queue.ingest(.data("r\(number)"))
            await queue.ingest(.end(command: number, timestamp: 0, flags: 1))
        }

        let results = try await [first, second, third]
        let writeOrder = recorder.all().map { $0.trimmingCharacters(in: .newlines) }
        #expect(Set(writeOrder) == ["cmd-a", "cmd-b", "cmd-c"], "all three commands should be written")

        // Each command's result should equal the reply corresponding to its position in the write order.
        for (command, response) in zip(["cmd-a", "cmd-b", "cmd-c"], results) {
            let position = writeOrder.firstIndex(of: command)!
            #expect(response.lines == ["r\(position + 1)"],
                    "\(command) is at write position \(position + 1), should get r\(position + 1), got \(response.lines)")
        }
    }

    @Test("An error response carries the text inside the block")
    func errorResponseCarriesBlockText() async throws {
        let queue = TmuxCommandQueue { _ in }
        async let response = queue.send("bogus")
        try await Task.sleep(for: .milliseconds(20))

        // The error text is inside the block; the %error line itself has only three numbers.
        await queue.ingest(.begin(command: 7, timestamp: 0, flags: 1))
        await queue.ingest(.data("parse error: unknown command: bogus"))
        await queue.ingest(.error(command: 7, timestamp: 0, flags: 1))

        let result = try await response
        #expect(result.isError)
        #expect(result.lines == ["parse error: unknown command: bogus"])
    }

    @Test("An output event inside a block is not collected")
    func outputEventsInsideBlockAreNotCollected() async throws {
        let queue = TmuxCommandQueue { _ in }
        async let response = queue.send("list-panes")
        try await Task.sleep(for: .milliseconds(20))

        await queue.ingest(.begin(command: 1, timestamp: 0, flags: 1))
        await queue.ingest(.output(pane: "%0", bytes: Array("noise".utf8)))
        await queue.ingest(.data("%0|80x24"))
        await queue.ingest(.end(command: 1, timestamp: 0, flags: 1))

        #expect(try await response.lines == ["%0|80x24"])
    }

    /// Regression test: at attach tmux itself sends a block with flags=0, which corresponds to no command.
    /// If it were treated as a reply, it would steal the first waiter, and every later reply would be off by one.
    @Test("An unrequested block does not steal a waiter")
    func unsolicitedBlockDoesNotStealWaiter() async throws {
        let queue = TmuxCommandQueue { _ in }
        async let response = queue.send("list-panes")
        try await Task.sleep(for: .milliseconds(20))

        // The unrequested block at attach time: flags = 0
        await queue.ingest(.begin(command: 276, timestamp: 0, flags: 0))
        await queue.ingest(.end(command: 276, timestamp: 0, flags: 0))

        // The real reply: flags = 1
        await queue.ingest(.begin(command: 281, timestamp: 0, flags: 1))
        await queue.ingest(.data("%0|80x24"))
        await queue.ingest(.end(command: 281, timestamp: 0, flags: 1))

        let result = try await response
        #expect(result.command == 281, "the waiter was stolen by the unrequested block")
        #expect(result.lines == ["%0|80x24"])
        #expect(await queue.unsolicitedBlockCount == 1)
    }

    @Test("failAll rejects all waiting commands")
    func failAllRejectsPendingCommands() async throws {
        let queue = TmuxCommandQueue { _ in }
        async let response = queue.send("list-sessions")
        try await Task.sleep(for: .milliseconds(20))
        await queue.failAll(TmuxCommandQueue.QueueError.disconnected)

        // Use do/catch rather than #expect(throws:): the macro captures the async let variable and does not compile.
        do {
            _ = try await response
            Issue.record("a pending command should throw after disconnect")
        } catch {
            #expect(error as? TmuxCommandQueue.QueueError == .disconnected)
        }
    }

    /// One send must correspond to exactly one reply block for FIFO pairing to hold. Measured (tmux 3.6a control mode):
    /// a command with an LF is split into several, a line starting with `#` is a comment and produces no reply block, **an empty line makes tmux `%exit` directly**.
    /// These are rejected before writing, without registering a waiter or touching the fd.
    @Test("Rejects commands that would make the number of reply blocks disagree", arguments: [
        ("rename-window \"a\nb\"", TmuxCommandQueue.CommandRejection.containsLineBreak),
        ("display-message -p a\r", .containsLineBreak),
        ("", .empty),
        ("   ", .empty),
        ("# comment", .comment),
        ("  #comment", .comment),
    ])
    func rejectsCommandsThatBreakFraming(command: String, reason: TmuxCommandQueue.CommandRejection) async {
        let recorder = Recorder()
        let queue = TmuxCommandQueue { text in recorder.record(text) }
        do {
            _ = try await queue.send(command)
            Issue.record("should have been rejected: \(command.debugDescription)")
        } catch {
            #expect(error as? TmuxCommandQueue.QueueError == .rejected(reason))
        }
        #expect(recorder.all().isEmpty, "a rejected command must not be written to tmux")
    }

    /// A `#` inside double quotes and an escaped newline are normal commands and must not be caught by mistake.
    @Test("Legal commands pass as usual", arguments: [
        "rename-window -t @1 \"a##b\"",
        #"set-buffer -b imux-paste -- "a\nb""#,
    ])
    func acceptsWellFormedCommands(command: String) {
        #expect(TmuxCommandQueue.rejection(for: command) == nil)
    }

    /// A send after disconnect must not hang a waiter, let alone write the fd: the fd number may already have been reused by the system.
    @Test("A send after failAll fails immediately and writes nothing")
    func sendAfterFailAllFailsWithoutWriting() async {
        let recorder = Recorder()
        let queue = TmuxCommandQueue { text in recorder.record(text) }
        await queue.failAll(TmuxCommandQueue.QueueError.disconnected)
        do {
            _ = try await queue.send("list-sessions")
            Issue.record("a send after close should throw")
        } catch {
            #expect(error as? TmuxCommandQueue.QueueError == .disconnected)
        }
        #expect(recorder.all().isEmpty)
    }

    /// A local unix socket drops nothing; in an in-order reply protocol a head timeout has only one explanation: the server is stuck,
    /// or the stream is misaligned. Dropping just this one waiter will not do — its late reply would be paired with the next command.
    /// So the whole queue is declared dead: all waiters receive timedOut, onStall tells the owner to disconnect, and later sends are refused.
    @Test("A head timeout declares the connection faulty: all fail, the owner is notified, later sends are refused")
    func headTimeoutFailsQueueAndNotifiesOwner() async {
        let recorder = Recorder()
        let stalls = StallCounter()
        let queue = TmuxCommandQueue(write: { text in recorder.record(text) },
                                     timeout: .milliseconds(100),
                                     onStall: { stalls.increment() })
        async let first = queue.send("display-message -p a")
        async let second = queue.send("display-message -p b")
        // Use do/catch rather than a closure: an async let variable cannot be captured by a closure.
        var errors: [TmuxCommandQueue.QueueError?] = []
        do { _ = try await first; Issue.record("a command with no reply should time out") } catch {
            errors.append(error as? TmuxCommandQueue.QueueError)
        }
        do { _ = try await second; Issue.record("a command with no reply should time out") } catch {
            errors.append(error as? TmuxCommandQueue.QueueError)
        }
        #expect(errors == [.timedOut, .timedOut])
        #expect(stalls.value == 1)
        do {
            _ = try await queue.send("display-message -p c")
            Issue.record("a send after being declared dead should throw")
        } catch {
            #expect(error as? TmuxCommandQueue.QueueError == .disconnected)
        }
        #expect(recorder.all().count == 2, "nothing may be written after being declared dead")
    }

    @Test("A command answered in time does not trigger a timeout")
    func timelyRepliesDoNotStall() async throws {
        let recorder = Recorder()
        let stalls = StallCounter()
        let queue = TmuxCommandQueue(write: { text in recorder.record(text) },
                                     timeout: .milliseconds(150),
                                     onStall: { stalls.increment() })
        for round in 1...3 {
            async let response = queue.send("display-message -p \(round)")
            #expect(await recorder.waitForWrites(round))
            await queue.ingest(.begin(command: round, timestamp: 0, flags: 1))
            await queue.ingest(.data("\(round)"))
            await queue.ingest(.end(command: round, timestamp: 0, flags: 1))
            let text = try await response.text
            #expect(text == "\(round)")
        }
        try await Task.sleep(for: .milliseconds(400))
        #expect(stalls.value == 0, "a command that has already been answered must not be declared dead by the timer")
        async let later = queue.send("display-message -p later")
        #expect(await recorder.waitForWrites(4))
        await queue.ingest(.begin(command: 4, timestamp: 0, flags: 1))
        await queue.ingest(.end(command: 4, timestamp: 0, flags: 1))
        _ = try await later
    }

    private final class StallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }
}
