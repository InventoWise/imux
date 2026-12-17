import Darwin
import Foundation
import Testing
@testable import TmuxCore

@Suite("PTY transport layer")
struct PTYTests {
    @Test("open returns a usable descriptor and size")
    func openReturnsUsableDescriptors() throws {
        let pty = try PTY.open(rows: 24, cols: 80)
        defer { close(pty.master); close(pty.slave) }
        #expect(pty.master > 0)
        #expect(pty.slave > 0)

        var ws = winsize()
        #expect(ioctl(pty.slave, TIOCGWINSZ, &ws) == 0)
        #expect(ws.ws_row == 24)
        #expect(ws.ws_col == 80)
    }

    /// Regression test: the PTY line discipline has ECHO on by default and would echo back the commands we write in verbatim.
    /// The measured symptom was the parser reading its own "kill-server\r\n". cfmakeraw is required.
    @Test("raw mode suppresses echo")
    func rawModeSuppressesEcho() throws {
        let pty = try PTY.open()
        defer { close(pty.master); close(pty.slave) }

        let payload = "list-sessions\n"
        payload.withCString { _ = write(pty.master, $0, strlen($0)) }

        var inbound = [UInt8](repeating: 0, count: 128)
        let n = read(pty.slave, &inbound, inbound.count)
        #expect(n > 0, "the slave should receive the data written to the master")
        #expect(String(bytes: inbound[0..<Swift.max(0, n)], encoding: .utf8) == payload)

        let flags = fcntl(pty.master, F_GETFL)
        _ = fcntl(pty.master, F_SETFL, flags | O_NONBLOCK)
        var echoed = [UInt8](repeating: 0, count: 128)
        let e = read(pty.master, &echoed, echoed.count)
        #expect(e <= 0,
                "the master should not receive an echo; got \(String(bytes: echoed[0..<Swift.max(0, e)], encoding: .utf8) ?? "")")
    }

    /// Non-raw mode must keep ONLCR: a bare LF in program output has to become CRLF,
    /// otherwise the screen steps downward like a staircase. Gate 2 failed for the first time right here.
    @Test("non-raw mode keeps ONLCR")
    func nonRawModeKeepsNewlineTranslation() throws {
        let pty = try PTY.open(raw: false)
        defer { close(pty.master); close(pty.slave) }

        var t = termios()
        #expect(tcgetattr(pty.slave, &t) == 0)
        #expect(t.c_oflag & tcflag_t(ONLCR) != 0, "ONLCR was turned off, a bare LF will not become CRLF")
    }

    @Test("transport spawns a process and streams its output")
    func transportSpawnsProcessAndStreamsOutput() async throws {
        let transport = PTYTransport()
        try await transport.start(executable: "/bin/echo", arguments: ["imux-spike-hello"])

        var received = Data()
        for await chunk in transport.bytes {
            received.append(chunk)
            if String(decoding: received, as: UTF8.self).contains("imux-spike-hello") { break }
        }
        #expect(String(decoding: received, as: UTF8.self).contains("imux-spike-hello"))
        await transport.terminate()
    }

    /// Stress test: **terminate while output is in flight**, repeated 320 times.
    ///
    /// Background: the old implementation used `FileHandle.readabilityHandler`, and removing the handler does not wait for the callback that is running, so the callback
    /// could read from an already `close`d master, and `availableData` threw `NSFileHandleOperationException`
    /// (`Bad file descriptor`); Swift cannot catch ObjC exceptions, and **the whole test process aborted**. In the full test run of 2026-09-19
    /// it reproduced twice out of three runs.
    ///
    /// **This test cannot deterministically reproduce that race** — 320 runs on the old implementation (including 8-way concurrency) never hit it once, and that window
    /// is wide enough only under the heavy load of a full test run. The real guarantee is structural: `close` moved into the read source's cancel handler, and the cancel handler
    /// is guaranteed to run after any in-flight event, so read and close cannot be concurrent. This test guards "repeated start/stop causes no other trouble".
    /// The output source has its own upper bound (`seq`), so even a crash midway leaves no idle-spinning orphan process.
    @Test("Repeated terminate while output is in flight: no crash, no orphans")
    func terminateWhileStreamingDoesNotCrash() async throws {
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<40 {
                        let transport = PTYTransport()
                        // The output source has its own upper bound (seq), so even a crash midway leaves no idle-spinning orphan process.
                        try? await transport.start(executable: "/bin/sh",
                                                   arguments: ["-c", "seq 1 2000000"])
                        // **Do not drain**: the data stays readable, so the read callback keeps running, and only then does terminate hit that window.
                        try? await Task.sleep(for: .milliseconds(2))
                        await transport.terminate()
                    }
                }
            }
        }
    }
}
