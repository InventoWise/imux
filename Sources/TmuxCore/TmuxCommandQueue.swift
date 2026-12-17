import Foundation

public struct CommandResponse: Sendable, Equatable {
    public let command: Int
    public let lines: [String]
    public let isError: Bool

    public var text: String { lines.joined(separator: "\n") }
}

/// The command pipeline. tmux processes commands in order and replies in order, so commands can be sent back to back
/// and replies matched FIFO. A serial "send one, wait for one" would block at the head of the queue under high load.
public actor TmuxCommandQueue {
    public enum QueueError: Error, Equatable {
        case disconnected
        case writeFailed(String)
        /// The head command got no reply within the time limit, and the whole queue is declared dead (see `timeout` of `init`).
        case timedOut
        /// Rejected before writing: this command would make the number of reply blocks disagree with the number of sends.
        case rejected(CommandRejection)
    }

    /// Why it was rejected. Deliberately carries no command text: the pipeline also runs `TmuxInput.rawCommand`,
    /// which is the bytes the user typed into the terminal verbatim.
    public enum CommandRejection: Equatable, Sendable {
        /// Control mode reads commands line by line, and a single LF / CR splits them into several. User text must first go through `TmuxInput.shellEscape`.
        case containsLineBreak
        /// An empty line makes tmux `%exit` directly (measured on 3.6a) and the whole connection is gone.
        case empty
        /// A leading `#` is a comment; tmux sends no reply block, and the waiter would wait forever.
        case comment
    }

    /// One send must correspond to exactly one reply block for the FIFO pairing to hold; shapes that break this are stopped here.
    ///
    /// `;` is not checked: it is a command separator only outside quotes, and checking would have to replicate tmux's tokenization. User text always goes into
    /// double quotes (`shellEscape`) or goes through hex (`send-keys -H`); a bare `;` can only be a mistake in the code.
    public static func rejection(for command: String) -> CommandRejection? {
        if command.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            return .containsLineBreak
        }
        let trimmed = command.drop(while: { $0 == " " || $0 == "\t" })
        if trimmed.isEmpty { return .empty }
        if trimmed.first == "#" { return .comment }
        return nil
    }

    /// The write closure, which `send(_:)` uses to write the command bytes to tmux.
    ///
    /// Contract: **the write must complete synchronously** — the actual write must not be dispatched to another Task or thread to run asynchronously.
    /// `send` relies on "putting the continuation into `pending`" and "calling this closure" being in the same uninterruptible
    /// actor critical section, so that the index of the waiter in `pending` strictly corresponds to the position of its bytes in the fd stream —
    /// the correctness of FIFO reply matching rests on this atomicity. The real implementation
    /// (the closure returned by `PTYTransport.makeWriter()`, which ends up calling `PTY.writeAll`) is a synchronous blocking write
    /// and satisfies this contract. A test double once made the write asynchronous with `Task { ... }`, silently violating this
    /// never-written contract and producing one flaky test (the order was scrambled by the measurement channel; the production code itself had no
    /// mismatch window) — see `.superpowers/sdd/2026-08-12-mux-phase2-tabs/queue-investigation.md` for details.
    private let write: @Sendable (String) throws -> Void

    private struct Waiter {
        let id: UInt64
        let deadline: SuspendingClock.Instant?
        /// The first word of the command (`list-panes`, `send-keys`). Used by the timeout log; the full text does not go into the log (`ProtocolLog`).
        let verb: Substring
        let continuation: CheckedContinuation<CommandResponse, Error>
    }
    private var pending: [Waiter] = []
    private var nextWaiterID: UInt64 = 0
    private let timeout: Duration?
    private let onStall: (@Sendable () -> Void)?
    /// Watch only the head of the queue: in an in-order reply protocol, if the head has not timed out, those behind cannot time out.
    private var watchdog: Task<Void, Never>?
    /// True after `failAll`. From then on send fails directly: it neither hangs a waiter (nobody would ever resume it),
    /// nor writes the fd (a closed fd number may already have been reused by the system for another file).
    private var closed = false
    private var collectingCommand: Int?
    private var collectingIsReply = false
    private var collected: [String] = []

    /// How many unrequested blocks were received (`%begin` flags=0). For diagnostics only.
    public private(set) var unsolicitedBlockCount = 0

    /// - Parameters:
    ///   - write: the closure that writes commands, must complete the write synchronously — see the doc comment of the `write` property for the full contract.
    ///   - timeout: the upper bound for the head command to wait for a reply; nil = no timing (for unit tests only). A timeout is **not** "this one is slow":
    ///     tmux goes over a local unix socket, drops nothing and replies in order; measured round-trip p99 = 1.39ms, so no reply can only mean the server
    ///     is stuck or the stream is misaligned. Dropping just this one waiter would not work either — its late reply would be paired with the next command. So
    ///     the whole queue is declared dead: all waiters receive `timedOut`, sends are refused afterwards, then `onStall` is called so the owner tears the connection down.
    ///     Timing uses `SuspendingClock`: it does not advance while the Mac sleeps, so on wake the slept time is not counted as no reply.
    ///   - onStall: called once after the queue is declared dead.
    public init(write: @escaping @Sendable (String) throws -> Void,
                timeout: Duration? = nil,
                onStall: (@Sendable () -> Void)? = nil) {
        self.write = write
        self.timeout = timeout
        self.onStall = onStall
    }

    /// Registering the continuation and writing the command are atomic inside the actor,
    /// so a reply can never arrive before registration.
    public func send(_ command: String) async throws -> CommandResponse {
        if let reason = Self.rejection(for: command) { throw QueueError.rejected(reason) }
        guard !closed else { throw QueueError.disconnected }
        return try await withCheckedThrowingContinuation { continuation in
            nextWaiterID += 1
            pending.append(Waiter(id: nextWaiterID,
                                  deadline: timeout.map { SuspendingClock.now.advanced(by: $0) },
                                  verb: command.split(separator: " ", maxSplits: 1).first ?? "",
                                  continuation: continuation))
            do {
                try write(command + "\n")
            } catch {
                pending.removeLast()
                continuation.resume(throwing: QueueError.writeFailed("\(error)"))
                return
            }
            armWatchdog()
        }
    }

    private func armWatchdog() {
        guard timeout != nil, watchdog == nil else { return }
        watchdog = Task { [weak self] in await self?.watchHead() }
    }

    /// Sleep until the head's deadline; on waking, if the head is still the same one, declare it dead; if it changed, keep watching the new head.
    private func watchHead() async {
        while !closed, let head = pending.first, let deadline = head.deadline {
            try? await Task.sleep(until: deadline, clock: .suspending)
            guard !closed else { break }
            if pending.first?.id == head.id {
                stall()
                break
            }
        }
        watchdog = nil
    }

    private func stall() {
        ProtocolLog.logger.error(
            "Head command timed out with no reply, connection declared faulty; head \(String(self.pending.first?.verb ?? ""), privacy: .public), failed waiters \(self.pending.count)")
        failAll(QueueError.timedOut)
        onStall?()
    }

    public func ingest(_ message: ControlMessage) {
        switch message {
        case .begin(let command, _, let flags):
            collectingCommand = command
            // tmux itself sends a block at the moment of attach that corresponds to no command, with flags 0;
            // command replies have flags 1. Without telling them apart this unrequested block would steal the first waiter,
            // and every later reply would be off by one — measured symptom: list-panes returned the handshake's response.
            collectingIsReply = flags != 0
            if !collectingIsReply { unsolicitedBlockCount += 1 }
            collected = []

        case .data(let line):
            if collectingCommand != nil { collected.append(line) }

        case .end(let command, _, _), .error(let command, _, _):
            var isError = false
            if case .error = message { isError = true }
            let lines = collected
            let openedCommand = collectingCommand
            let wasReply = collectingIsReply
            let matched = openedCommand == command && wasReply
            collectingCommand = nil
            collectingIsReply = false
            collected = []
            // When matched is false this block is dropped and no waiter is removed from pending. Normally there is only one source:
            // the unrequested block with flags=0 (the one at attach time), benignly skipped. "%end number differs from %begin"
            // was once treated as a theoretical case, but a single line of screen text `%end 1 2 1` can actually produce it (fixture
            // `capture_end_lookalike`); now `ControlStreamReader` accepts only a terminator that matches %begin field by field, so this path
            // is no longer reachable. If it is still misaligned, every reply goes to the next waiter and the last
            // one never gets its block — the watchdog declares the whole queue dead within `timeout`, so it does not hang forever.
            guard matched, !pending.isEmpty else {
                if wasReply {
                    ProtocolLog.logger.error(
                        "Dropped reply block #\(command): the block that opened it \(String(describing: openedCommand), privacy: .public), waiters \(self.pending.count)")
                }
                return
            }
            pending.removeFirst().continuation.resume(
                returning: CommandResponse(command: command, lines: lines, isError: isError))

        default:
            break
        }
    }

    /// The connection is gone: all waiters receive `error`, and the queue is closed from then on (see `closed`).
    public func failAll(_ error: Error) {
        closed = true
        watchdog?.cancel()
        watchdog = nil
        let waiting = pending
        pending = []
        collectingCommand = nil
        collected = []
        for waiter in waiting { waiter.continuation.resume(throwing: error) }
    }
}
