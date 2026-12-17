import Foundation

/// A time-bounded **synchronous** subprocess: for one-off probes before connecting (finding tmux, reading the version) and for exit cleanup.
///
/// These call sites used to "run to completion": `readDataToEndOfFile` plus `waitUntilExit`. Two situations would hang
/// the calling thread (often the main thread) forever:
/// - `tmux list-sessions` does not return when the server is frozen (measured with SIGSTOP on an isolated socket);
/// - the login shell's dotfiles start a background job, and a grandchild process inherits stdout without closing it, so the pipe read never sees EOF.
///
/// Approach: wait for **process exit** rather than pipe EOF, and read the pipe on a separate thread, accumulating as it goes. On timeout, SIGTERM,
/// then SIGKILL after a grace period, and return nil. When the process exits on time but the pipe is still held by a grandchild, give the reader thread a short grace period,
/// and return what has already been written — `command -v tmux` has finished writing before the shell exits.
///
/// Only the pid of the direct child is watched: grandchildren are not killed, and the reader thread they hold open waits until they exit themselves. That is the cost of
/// one thread, no longer a frozen UI. For async scenarios use `PortForensics.SystemProcessRunner`.
public enum BoundedSubprocess {
    /// Time given to the reader thread to finish when the process has exited but the pipe has not reached EOF.
    static let drainGrace: DispatchTimeInterval = .milliseconds(300)
    /// Time to wait for exit after SIGTERM; after that, SIGKILL.
    static let killGrace: DispatchTimeInterval = .seconds(1)

    /// The complete result when the process exits on time.
    public struct Output: Equatable, Sendable {
        public let status: Int32
        public let stdout: String
        /// Collected only when `captureStderr: true`, otherwise an empty string.
        public let stderr: String
    }

    /// - Returns: the full stdout; nil on timeout.
    /// - Throws: the process cannot start at all (stale path, no execute permission).
    public static func capture(_ executable: String, _ arguments: [String],
                               environment: [String: String]? = nil,
                               timeout: Duration) throws -> String? {
        try run(executable, arguments, environment: environment, timeout: timeout)?.stdout
    }

    /// Same as `capture`, plus the exit code, and stderr on demand. Use it when you need to tell "why it failed":
    /// exit code 1 from `list-sessions` can be either `no server running` or a client/server
    /// version incompatibility (`server exited unexpectedly`); only stderr can tell them apart (see `TmuxVersionMismatch`).
    public static func run(_ executable: String, _ arguments: [String],
                           environment: [String: String]? = nil,
                           captureStderr: Bool = false,
                           timeout: Duration) throws -> Output? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let pipe = Pipe()
        process.standardOutput = pipe
        let errorPipe = captureStderr ? Pipe() : nil
        process.standardError = errorPipe ?? FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()

        let output = OutputBuffer()
        let errors = OutputBuffer()
        let drained = DispatchSemaphore(value: 0)
        drain(pipe.fileHandleForReading, into: output, then: drained)
        if let errorPipe { drain(errorPipe.fileHandleForReading, into: errors, then: drained) }

        guard exited.wait(timeout: .now() + dispatchInterval(timeout)) == .success else {
            process.terminate()
            if exited.wait(timeout: .now() + killGrace) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
            }
            return nil
        }
        // The two pipes share one grace period: the one held by a grandchild must not drag the other down with it.
        let deadline = DispatchTime.now() + drainGrace
        for _ in 0..<(errorPipe == nil ? 1 : 2) { _ = drained.wait(timeout: deadline) }
        return Output(status: process.terminationStatus, stdout: output.text, stderr: errors.text)
    }

    private static func drain(_ handle: FileHandle, into buffer: OutputBuffer, then done: DispatchSemaphore) {
        Thread {
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
            }
            done.signal()
        }.start()
    }

    /// Run `capture` on a separate thread, for callers on the MainActor. Uses `Thread` rather than the cooperative pool:
    /// a blocking body must not occupy a cooperative-pool thread (same reason as `runOffPool` of `SystemProcessRunner`).
    ///
    /// Do not switch tmux commands to `SystemProcessRunner`: the tmux client hands its own stdout to the server
    /// to write directly, and when the server is frozen the write end of the pipe stays open inside the server process, so the wait-for-EOF approach cannot even enforce its timeout
    /// (measured with SIGSTOP on `list-sessions` on an isolated socket). What we wait for here is process exit, so it is unaffected.
    public static func captureOffMainThread(_ executable: String, _ arguments: [String],
                                            environment: [String: String]? = nil,
                                            timeout: Duration) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            Thread {
                continuation.resume(with: Result {
                    try capture(executable, arguments, environment: environment, timeout: timeout)
                })
            }.start()
        }
    }

    /// The off-main version of `run`, same reasoning as `captureOffMainThread`.
    public static func runOffMainThread(_ executable: String, _ arguments: [String],
                                        environment: [String: String]? = nil,
                                        captureStderr: Bool = false,
                                        timeout: Duration) async throws -> Output? {
        try await withCheckedThrowingContinuation { continuation in
            Thread {
                continuation.resume(with: Result {
                    try run(executable, arguments, environment: environment,
                            captureStderr: captureStderr, timeout: timeout)
                })
            }.start()
        }
    }

    private static func dispatchInterval(_ duration: Duration) -> DispatchTimeInterval {
        let (seconds, attoseconds) = duration.components
        return .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
    }

    /// Written by the reader thread, read by the calling thread, guarded by a lock.
    private final class OutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ chunk: Data) { lock.withLock { data.append(chunk) } }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }
}
