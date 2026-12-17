import Foundation

public actor TmuxControlClient {
    public struct Config: Sendable {
        public var tmuxPath: String
        public var socketName: String
        public var sessionName: String
        public var rows: UInt16
        public var cols: UInt16
        /// The **base** environment given to the spawned `tmux -CC`; inherits this process's by default.
        /// `connect()` runs `TmuxLocale.utf8Hardened` over this base —
        /// the field exists so tests can feed in "a GUI app environment without LANG";
        /// no other caller in production needs to touch it.
        public var environment: [String: String]
        /// The upper bound on how long one command waits for a reply; beyond it the connection is declared faulty and disconnected (see `TmuxCommandQueue.init` for why).
        /// Production uses the default; tests shrink it to drive the "server stuck" path.
        public var commandTimeout: Duration

        public init(tmuxPath: String, socketName: String, sessionName: String,
                    rows: UInt16 = 24, cols: UInt16 = 80,
                    environment: [String: String] = ProcessInfo.processInfo.environment,
                    commandTimeout: Duration = TmuxControlClient.defaultCommandTimeout) {
            self.tmuxPath = tmuxPath
            self.socketName = socketName
            self.sessionName = sessionName
            self.rows = rows
            self.cols = cols
            self.environment = environment
            self.commandTimeout = commandTimeout
        }
    }

    /// Same value as `CommandPipeline.defaultCommandTimeout`: measured round-trip p99 = 1.39ms, four orders of magnitude of headroom.
    public static let defaultCommandTimeout: Duration = .seconds(10)

    /// The upper bound on how long `connect()` waits for the handshake reply.
    public static let handshakeTimeout: Duration = .seconds(5)

    /// The reason sent with `.exit` when the queue is declared dead. Not a `%exit` sent by tmux but iMux's own conclusion,
    /// so it was written as a human-readable message for the recovery panel to display directly.
    /// Sentinel: put into `.exit(reason:)` when iMux itself decides on a timeout. The UI layer recognizes it and shows the translation (TmuxCore carries no UI text).
    public static let stallExitReason = "imux: command timed out with no reply"

    public enum ClientError: Error, Equatable {
        case alreadyConnected
        case notConnected
        case handshakeTimeout
        /// The handshake got a reply that is not its own — the replies and waiters are misaligned.
        case handshakeMisaligned(got: String)
    }

    public let config: Config
    private let transport = PTYTransport()
    private var queue: TmuxCommandQueue?
    private var pump: Task<Void, Never>?
    private var eventContinuation: AsyncStream<ControlMessage>.Continuation?
    private var hasTornDown = false
    public nonisolated let events: AsyncStream<ControlMessage>

    public init(config: Config) {
        self.config = config
        var cont: AsyncStream<ControlMessage>.Continuation!
        self.events = AsyncStream<ControlMessage> { cont = $0 }
        self.eventContinuation = cont
    }

    public func connect() async throws {
        guard queue == nil else { throw ClientError.alreadyConnected }

        let transport = self.transport
        try await transport.start(
            executable: config.tmuxPath,
            arguments: ["-L", config.socketName, "-CC",
                        "attach-session", "-t", config.sessionName],
            rows: config.rows, cols: config.cols,
            // Without this step, non-ASCII window names / pane titles / working directories would be
            // turned into a row of `_` by tmux's format expansion — a GUI app's environment usually has not even LANG.
            // See `TmuxLocale` for the reasoning and blast radius.
            environment: TmuxLocale.utf8Hardened(config.environment))

        // The writer is bound to the fd and runs synchronously, ensuring that "register the waiter" and "write the command" complete in one critical section.
        let writer = try await transport.makeWriter()
        let commandQueue = TmuxCommandQueue(
            write: writer, timeout: config.commandTimeout,
            onStall: { [weak self] in Task { await self?.handleStall() } })
        self.queue = commandQueue

        let continuation = eventContinuation
        pump = Task { [weak self] in
            var reader = ControlStreamReader()
            for await chunk in transport.bytes {
                for message in reader.push(chunk) {
                    await commandQueue.ingest(message)
                    continuation?.yield(message)
                    if case .exit(let reason) = message {
                        ProtocolLog.logger.notice(
                            "Control stream ended: read %exit, reason \"\(reason ?? "", privacy: .public)\"")
                        await self?.handleExit()
                    }
                }
                if reader.finished { break }
            }
            if !reader.finished { await self?.noteUnexpectedStreamEnd() }
            await self?.handleExit()
        }

        // Handshake: the connection is truly ready only when the first command after connecting gets a reply.
        let handshake: CommandResponse
        do {
            handshake = try await withThrowingTaskGroup(of: CommandResponse.self) { group in
                group.addTask { try await commandQueue.send("display-message -p imux-ready") }
                group.addTask {
                    try await Task.sleep(for: Self.handshakeTimeout)
                    // `send` does not respond to cancellation, and the group must wait for it to finish before exiting: unless the handshake in the queue is failed here,
                    // we would have to wait for the command queue's own timeout (10 seconds). Old server + new client
                    // (3.3a + 3.6a): measured, connect dragged on for 10.7 seconds before failing.
                    await commandQueue.failAll(ClientError.handshakeTimeout)
                    throw ClientError.handshakeTimeout
                }
                let first = try await group.next()!
                group.cancelAll()
                return first
            }
        } catch {
            // The handshake did not succeed; the PTY and tmux child process have already been started, so tear them down cleanly before throwing.
            await disconnect()
            throw error
        }
        // Assert that the handshake got its own reply. If tmux changes the semantics of %begin flags,
        // and unrequested blocks start stealing waiters again, this blows up immediately — rather than silently shifting every reply by one.
        guard handshake.text == "imux-ready" else {
            await disconnect()
            throw ClientError.handshakeMisaligned(got: handshake.text)
        }
    }

    public func run(_ command: String) async throws -> CommandResponse {
        guard let queue else { throw ClientError.notConnected }
        return try await queue.send(command)
    }

    public func disconnect() async {
        pump?.cancel()
        pump = nil
        await teardown()
    }

    /// The tmux side ended (received %exit or the stream closed).
    ///
    /// It must go through the same cleanup as disconnect: earlier this missed transport.terminate(),
    /// so every time the server disappeared an unclosed PTY master fd and a Process were left behind.
    /// Measured: 5 connections leaked 5 fds.
    private func handleExit() async {
        await teardown()
    }

    /// The stream ended without a `%exit`. Teardown by our own `disconnect()` / declared-dead does not count — in those cases
    /// `hasTornDown` is already true; only unexpected events such as the server being killed or the PTY dropping are recorded.
    private func noteUnexpectedStreamEnd() {
        guard !hasTornDown else { return }
        ProtocolLog.logger.error("Control stream ended: PTY closed, no %exit read")
    }

    /// The command queue is declared dead (head timeout). Add an `.exit` carrying the reason to the event stream, then tear down: the owner already
    /// treats `.exit` as "the connection is gone", and the reason will show up in the recovery panel; without it only the stream end remains,
    /// and the user would see a bare "Disconnected" with no reason.
    private func handleStall() async {
        guard !hasTornDown else { return }
        eventContinuation?.yield(.exit(reason: Self.stallExitReason))
        await teardown()
    }

    /// Idempotent cleanup. handleExit is called from inside the pump, and the pump is iterating transport.bytes;
    /// terminate() finishes that stream and the loop then exits, so there is no reentrancy problem.
    private func teardown() async {
        guard !hasTornDown else { return }
        hasTornDown = true
        await queue?.failAll(ClientError.notConnected)
        queue = nil
        await transport.terminate()
        eventContinuation?.finish()
        eventContinuation = nil
    }
}
