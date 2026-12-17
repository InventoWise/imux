import Darwin
import Foundation

/// Spawn a child process on a PTY and expose its output as an AsyncStream.
///
/// Note that `bytes` is a unicast stream: it can be iterated only once. In the spike each transport has just one consumer
/// (ControlClient's pump task), which is enough.
public actor PTYTransport {
    /// How much to read at a time. The kernel buffer of a PTY is far smaller than this; a large value just means fewer syscalls under a burst.
    private static let readChunk = 64 * 1024

    private var pty: PTYPair?
    private var process: Process?
    /// The read source of the master. **The duty to close the fd lies in its cancel handler**, see `terminate()`.
    private var readSource: DispatchSourceRead?
    private let continuation: AsyncStream<Data>.Continuation

    public nonisolated let bytes: AsyncStream<Data>

    public init() {
        var cont: AsyncStream<Data>.Continuation!
        self.bytes = AsyncStream<Data> { cont = $0 }
        self.continuation = cont
    }

    /// - Parameter environment: the child's environment. `nil` = inherit this process's
    ///   (the default behavior of `Process`). Callers that want to change the environment **must pass a complete copy** —
    ///   `Process.environment` overrides rather than merges, and stuffing in one or two variables wipes out `PATH`
    ///   and the like.
    public func start(executable: String, arguments: [String],
                      rows: UInt16 = 24, cols: UInt16 = 80, raw: Bool = true,
                      environment: [String: String]? = nil) throws {
        let pair = try PTY.open(rows: rows, cols: cols, raw: raw)
        self.pty = pair

        let slaveHandle = FileHandle(fileDescriptor: pair.slave, closeOnDealloc: false)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        if let environment { p.environment = environment }
        p.standardInput = slaveHandle
        p.standardOutput = slaveHandle
        p.standardError = slaveHandle
        try p.run()
        self.process = p
        // The child already holds the slave; if the parent kept it, EOF would never be read.
        close(pair.slave)

        self.readSource = Self.makeReadSource(master: pair.master, into: self.continuation)
        self.readSource?.resume()
    }

    /// The read source of the master.
    ///
    /// **Do not use `FileHandle.readabilityHandler`**: removing that handler does not wait for a callback that is already running to return,
    /// so "close the fd" and "read the fd" can run concurrently, and when the callback hits a closed descriptor `availableData` throws an ObjC exception
    /// (`NSFileHandleOperationException: Bad file descriptor`), which Swift cannot catch and the whole process aborts.
    /// It reproduced twice out of three runs in the full test run of 2026-09-19. A dispatch read source has no such hole: **the cancel handler is guaranteed to run after any in-flight event**,
    /// so putting `close` in it makes read and close unable to run concurrently.
    private static func makeReadSource(master: Int32,
                                       into continuation: AsyncStream<Data>.Continuation) -> DispatchSourceRead {
        let queue = DispatchQueue(label: "com.imux.pty-read")
        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        let capacity = readChunk
        // Allocate once and reuse: the event handler runs serially on this queue, so it never touches the same memory concurrently.
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity,
                                                      alignment: MemoryLayout<UInt8>.alignment)
        source.setEventHandler {
            let count = read(master, buffer, capacity)
            if count > 0 {
                continuation.yield(Data(bytes: buffer, count: count))
                return
            }
            if count < 0, errno == EINTR || errno == EAGAIN {
                return   // interrupted by a signal, or no data right now: wait for the next event
            }
            // count == 0 is EOF; once the child side has closed everything, reading the PTY master gives EIO, which is also EOF.
            continuation.finish()
            source.cancel()
        }
        source.setCancelHandler {
            buffer.deallocate()
            close(master)
        }
        return source
    }

    public func write(_ text: String) throws {
        guard let pty else { throw PTYError.notStarted }
        try PTY.writeAll(fd: pty.master, text: text)
    }

    /// Return a synchronous writer bound to the master fd.
    ///
    /// The caller (the command queue) must write **synchronously** inside its own critical section and must not await back to this actor:
    /// that would defer the write past the critical section, making the write order of concurrent commands differ from the registration order.
    public func makeWriter() throws -> @Sendable (String) throws -> Void {
        guard let pty else { throw PTYError.notStarted }
        let fd = pty.master
        return { text in try PTY.writeAll(fd: fd, text: text) }
    }

    public func resize(rows: UInt16, cols: UInt16) throws {
        guard let pty else { throw PTYError.notStarted }
        try PTY.setSize(fd: pty.master, rows: rows, cols: cols)
    }

    /// Disconnect. **Does not wait for the server's reply** (invariant in CLAUDE.md: the server may already be frozen).
    ///
    /// `close(master)` is left to the read source's cancel handler and not done here: see the comment on `makeReadSource`.
    public func terminate() {
        readSource?.cancel()
        continuation.finish()
        if let process, process.isRunning { process.terminate() }
        pty = nil
        process = nil
        readSource = nil
    }
}
